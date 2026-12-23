/**
 * [L4D2] Gnome Chompski Carryover
 *
 * 1) Detects which team (Versus) / the survivors (Coop) got Gnome Chompski
 *    into the END saferoom when a round/map finishes.
 * 2) Remembers that across the map change and, at the start of the next
 *    map/round, spawns Gnome Chompski in the START saferoom if the game did
 *    not already carry him over.
 *
 * Requires: Left 4 DHooks Direct (https://forums.alliedmods.net/showthread.php?p=2684897)
 *
 * NOTE: Written without access to a compiler or a live server. Treat as a
 * first draft: compile it, then test with sm_gnome_status / sm_gnome_spawn.
 */

#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <left4dhooks>

#define PLUGIN_VERSION   "1.0.0"
#define GNOME_MODEL      "models/props_junk/gnome.mdl"
#define TEAM_SURVIVOR    2
#define MAX_SPAWN_TRIES  15

public Plugin myinfo =
{
	name        = "[L4D2] Versus Gnome",
	author      = "Claude",
	description = "Tracks which team brought Gnome Chompski to the saferoom and respawns him next round/map",
	version     = PLUGIN_VERSION,
	url         = ""
};

ConVar g_cvEnable;
ConVar g_cvTeamMode;
ConVar g_cvSpawnFirstMap;
ConVar g_cvAnnounce;
ConVar g_cvDelay;
ConVar g_cvSpawnAfterWin;

// l4d2_versus_gnome_announce values (same as finale_escape_bonus_catchup_display).
#define ANNOUNCE_NONE              0 // server console only
#define ANNOUNCE_CHAT              1 // all chat
#define ANNOUNCE_LOSING_TEAM       2 // applied bonus: chat to the losing team, console to the winning team; the rest: consoles
#define ANNOUNCE_CONSOLE           3 // client consoles only
#define ANNOUNCE_CHAT_AND_CONSOLE  4 // all chat + client consoles

#define TEAM_INFECTED    3

// Where FindGnomeEx() looks.
#define GNOME_ANYWHERE  0
#define GNOME_IN_LAST   1   // end saferoom
#define GNOME_IN_FIRST  2   // start saferoom

// Earned during the CURRENT map (promoted to "carry" when the next map loads).
bool      g_bPendingEarned;
ArrayList g_PendingIds;
bool      g_bRecordedThisRound; // round_end fires several times per half; record/announce once

// Earned on the PREVIOUS map (used to decide who gets a gnome now).
bool      g_bCarryEarned;
ArrayList g_CarryIds;

Handle    g_hSpawnTimer;
bool      g_bFreeGnome; // this round spawns a gnome for everyone (map 1 with spawn_first_map)
int       g_iSpawnTries;

// Versus score bonus. Index 0 = first half (Team A), 1 = second half (Team B).
ConVar    g_cvBonus;
bool      g_bSecondHalf;
bool      g_bBonusEvaluated[2];
int       g_iBonus[2];
bool      g_bBonusApplied; // already added to the campaign scores this map
bool      g_bLateLoad;

/* ------------------------------------------------------------------ */
/*  Setup                                                              */
/* ------------------------------------------------------------------ */

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	g_bLateLoad = late;
	return APLRes_Success;
}

public void OnPluginStart()
{
	g_cvEnable   = CreateConVar("l4d2_versus_gnome_enable",    "1",   "Enable the plugin.", FCVAR_NONE, true, 0.0, true, 1.0);
	g_cvTeamMode = CreateConVar("l4d2_versus_gnome_team_mode", "1",   "0 = spawn the gnome for whoever is survivor next round.\n1 = only if the current survivors include a player from the team that earned it (Versus).", FCVAR_NONE, true, 0.0, true, 1.0);
	g_cvSpawnFirstMap = CreateConVar("l4d2_versus_gnome_spawn_first_map", "0", "0 = only Dark Carnival, where the gnome is won at c2m2: a gnome brought to the end saferoom respawns on c2m3, c2m4 and c2m5.\n1 = every campaign, Dark Carnival included: a gnome spawns in the start saferoom of each campaign's first map, and (with spawn_after_win) a gnome brought to the end saferoom respawns on the next map.", FCVAR_NONE, true, 0.0, true, 1.0);
	g_cvAnnounce = CreateConVar("l4d2_versus_gnome_announce",  "1",   "Where to show the gnome messages (always logged to server console). 0 = nowhere, 1 = all chat, 2 = applied bonus at the end of the map in the losing team's chat + winning team's consoles, all other messages in client consoles only, 3 = client consoles only, 4 = all chat + client consoles.", FCVAR_NONE, true, 0.0, true, 4.0);
	g_cvDelay    = CreateConVar("l4d2_versus_gnome_delay",     "3.0", "Seconds after round start before checking/spawning the gnome (gives the game time to carry him over itself).", FCVAR_NONE, true, 1.0, true, 30.0);

	g_cvSpawnAfterWin = CreateConVar("l4d2_versus_gnome_spawn_after_win", "1", "1 = when a team brings the gnome into the end saferoom, spawn a gnome for that team in the next map's start saferoom (carry-over).\n0 = no carry-over: the gnome only comes from the first map (spawn_first_map) or the Dark Carnival prize.", FCVAR_NONE, true, 0.0, true, 1.0);
	g_cvBonus    = CreateConVar("l4d2_versus_gnome_bonus",     "400", "Versus: campaign-score bonus for a team whose gnome is in the end saferoom when their half ends. 0 = off.", FCVAR_NONE, true, 0.0);

	AutoExecConfig(true, "l4d2_versus_gnome");

	g_PendingIds = new ArrayList(ByteCountToCells(32));
	g_CarryIds   = new ArrayList(ByteCountToCells(32));

	HookEvent("round_start",    Event_RoundStart,    EventHookMode_PostNoCopy);
	HookEvent("round_end",      Event_RoundEnd,      EventHookMode_PostNoCopy); // Versus halves
	HookEvent("map_transition", Event_MapTransition, EventHookMode_PostNoCopy); // Coop

	RegAdminCmd("sm_gnome_status", Cmd_Status, ADMFLAG_ROOT,   "Print tracked gnome state.");
	RegAdminCmd("sm_gnome_spawn",  Cmd_Spawn,  ADMFLAG_CHEATS, "Spawn a gnome in front of you (testing).");
}

public void OnMapStart()
{
	PrecacheModel(GNOME_MODEL, true);
	ResetBonus();

	// Reloaded mid-map: round_start won't tell us which half this is.
	g_bSecondHalf = g_bLateLoad && IsVersusLike() && view_as<bool>(GameRules_GetProp("m_bInSecondHalfOfRound"));
	g_bLateLoad = false;

	char map[64];
	GetCurrentMap(map, sizeof(map));

	// New campaign run or non-gnome map: forget everything.
	if (StrContains(map, "c2m1", false) == 0 || L4D_IsFirstMapInScenario() || !IsGnomeMap())
	{
		ResetAll();
		return;
	}

	// A transition happened last map -> promote "pending" to "carry".
	// (If it's just a wipe/restart of the same map, pending is empty and
	// the old carry data is kept.)
	if (g_bPendingEarned)
	{
		g_bCarryEarned = true;
		g_CarryIds.Clear();
		for (int i = 0; i < g_PendingIds.Length; i++)
		{
			char id[32];
			g_PendingIds.GetString(i, id, sizeof(id));
			g_CarryIds.PushString(id);
		}

		g_bPendingEarned = false;
		g_PendingIds.Clear();
	}
}

public void OnMapEnd()
{
	g_hSpawnTimer = null; // TIMER_FLAG_NO_MAPCHANGE already killed it
}

/* ------------------------------------------------------------------ */
/*  Part 1: detect who got the gnome into the end saferoom             */
/* ------------------------------------------------------------------ */

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
	RecordGnome();
}

/* ------------------------------------------------------------------ */
/*  Versus campaign-score bonus                                        */
/* ------------------------------------------------------------------ */

/**
 * Called when a Versus half ends. If the gnome is in the end saferoom (with
 * a living survivor), the team that was survivor this half gets the bonus.
 * Evaluated once per half.
 */
void EvaluateBonus(bool secondHalf)
{
	if (!g_cvEnable.BoolValue || g_cvBonus.IntValue <= 0 || !IsVersusLike())
		return;

	int idx = view_as<int>(secondHalf);
	if (g_bBonusEvaluated[idx])
		return;
	g_bBonusEvaluated[idx] = true;

	if (!IsGnomeInEndSaferoom())
		return;

	g_iBonus[idx] = g_cvBonus.IntValue;

	ShowMessage("\x04[Gnome]\x01 Gnome Chompski is in the safe room! %s earns +%d points.",
		secondHalf ? "Team B" : "Team A", g_iBonus[idx]);
}

// Fired by left4dhooks when a Versus half ends, before the scores are calculated.
public Action L4D2_OnEndVersusModeRound(bool countSurvivors)
{
	EvaluateBonus(g_bSecondHalf);
	return Plugin_Continue;
}

// Fired once per half, after the scores are calculated. Once both teams have
// played, add the bonus to the campaign scores.
//
// Don't do this in L4D_OnSetCampaignScores: that only changes the scoreboard's
// copy, which the game overwrites from the real scores (in the Versus director)
// between halves and maps. L4D2_SetVersusCampaignScores writes both. The getter
// reads the scoreboard's copy, which the game has just updated at this point.
public void L4D2_OnEndVersusModeRound_Post()
{
	if (!g_bSecondHalf || g_bBonusApplied || (g_iBonus[0] == 0 && g_iBonus[1] == 0))
		return;
	g_bBonusApplied = true;

	int scores[2];
	L4D2_GetVersusCampaignScores(scores);
	LogMessage("Applying gnome bonus. Team A: %d + %d, Team B: %d + %d",
		scores[0], g_iBonus[0], scores[1], g_iBonus[1]);

	scores[0] += g_iBonus[0];
	scores[1] += g_iBonus[1];
	L4D2_SetVersusCampaignScores(scores);

	ShowAppliedBonus(scores[0], scores[1]);
}

void ResetBonus()
{
	g_bBonusEvaluated[0] = false;
	g_bBonusEvaluated[1] = false;
	g_iBonus[0] = 0;
	g_iBonus[1] = 0;
	g_bBonusApplied = false;
}

/** True if a gnome is in the END saferoom and a living survivor is there too. */
bool IsGnomeInEndSaferoom()
{
	if (FindGnome(true) == -1)
		return false;

	// Require at least one living survivor in the end saferoom so a wipe
	// with a gnome lying around doesn't count.
	for (int c = 1; c <= MaxClients; c++)
	{
		if (!IsSurvivorAlive(c))
			continue;

		float pos[3];
		GetClientAbsOrigin(c, pos);
		if (L4D_IsPositionInLastCheckpoint(pos))
			return true;
	}
	return false;
}

public void Event_MapTransition(Event event, const char[] name, bool dontBroadcast)
{
	RecordGnome();
}

void RecordGnome()
{
	if (g_bRecordedThisRound || !g_cvEnable.BoolValue || !IsGnomeMap())
		return;

	if (L4D_IsMissionFinalMap()) // no "next map" after the finale
		return;

	if (!IsGnomeInEndSaferoom())
		return;

	g_bRecordedThisRound = true;

	// Record the human survivors as "the team that earned it".
	bool wasNew = !g_bPendingEarned;
	g_bPendingEarned = true;

	for (int c = 1; c <= MaxClients; c++)
	{
		if (!IsClientInGame(c) || IsFakeClient(c) || GetClientTeam(c) != TEAM_SURVIVOR)
			continue;

		char id[32];
		if (!GetClientAuthId(c, AuthId_Steam2, id, sizeof(id)))
			continue;

		if (g_PendingIds.FindString(id) == -1)
			g_PendingIds.PushString(id);
	}

	char label[32];
	GetSurvivorTeamLabel(label, sizeof(label));
	ShowMessage("\x04[Gnome]\x01 %s got Gnome Chompski to the safe room!", label);

	LogMessage("Gnome reached the end saferoom (%s). New record: %s, tracked humans: %d",
		IsVersusLike() ? "versus" : "coop", wasNew ? "yes" : "no (already recorded)", g_PendingIds.Length);
}

/* ------------------------------------------------------------------ */
/*  Part 2: respawn him in the next start saferoom                     */
/* ------------------------------------------------------------------ */

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	delete g_hSpawnTimer;
	g_iSpawnTries = 0;
	g_bRecordedThisRound = false;

	// Which half is this? Cached now because the flag may already have
	// flipped by the time round_end fires.
	g_bSecondHalf = IsVersusLike() && view_as<bool>(GameRules_GetProp("m_bInSecondHalfOfRound"));
	if (!g_bSecondHalf)
		ResetBonus(); // new map: clear both halves
	else
	{
		g_bBonusEvaluated[1] = false;
		g_iBonus[1] = 0;
	}

	if (!g_cvEnable.BoolValue)
		return;

	// A gnome for everyone on the first map of a campaign with spawn_first_map
	// (otherwise there would be no gnome to carry over).
	g_bFreeGnome = g_cvSpawnFirstMap.BoolValue && L4D_IsFirstMapInScenario();

	// Otherwise only a carried-over gnome (spawn_after_win), and without
	// spawn_first_map only on Dark Carnival 3/4/5.
	if (!g_bFreeGnome && (!g_cvSpawnAfterWin.BoolValue || !g_bCarryEarned || !IsCarryChapter()))
		return;

	g_hSpawnTimer = CreateTimer(g_cvDelay.FloatValue, Timer_TrySpawn, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_TrySpawn(Handle timer)
{
	if (++g_iSpawnTries > MAX_SPAWN_TRIES)
	{
		g_hSpawnTimer = null;
		return Plugin_Stop;
	}

	// Wrong team this half (Versus)? Nothing to do.
	bool every = g_bFreeGnome;
	if (!every && g_cvTeamMode.BoolValue && !CurrentSurvivorsEarnedIt())
	{
		g_hSpawnTimer = null;
		return Plugin_Stop;
	}

	// Already there (the game carried him over, or a map gnome sits in the
	// start saferoom) - don't duplicate. For a free gnome only a gnome
	// in the start saferoom counts, so e.g. the Fairgrounds prize gnome
	// elsewhere on the map doesn't block the spawn.
	if (FindGnomeEx(every ? GNOME_IN_FIRST : GNOME_ANYWHERE) != -1)
	{
		g_hSpawnTimer = null;
		return Plugin_Stop;
	}

	// Find a survivor standing in the start saferoom to anchor the spawn.
	int anchor = FindAnchorSurvivor();
	if (anchor == -1)
		return Plugin_Continue; // survivors not spawned/settled yet, retry

	float pos[3], ang[3], fwd[3];
	GetClientAbsOrigin(anchor, pos);
	GetClientEyeAngles(anchor, ang);
	GetAngleVectors(ang, fwd, NULL_VECTOR, NULL_VECTOR);
	pos[0] += fwd[0] * 48.0;
	pos[1] += fwd[1] * 48.0;
	pos[2] += 8.0;

	if (SpawnGnome(pos))
		ShowMessage(every
			? "\x04[Gnome]\x01 Gnome Chompski is waiting in the safe room."
			: "\x04[Gnome]\x01 Gnome Chompski followed you to the next safe room.");

	g_hSpawnTimer = null;
	return Plugin_Stop;
}

bool SpawnGnome(const float pos[3])
{
	int ent = CreateEntityByName("weapon_gnome");
	if (ent == -1)
	{
		LogError("Could not create weapon_gnome.");
		return false;
	}

	DispatchKeyValueVector(ent, "origin", pos);
	if (!DispatchSpawn(ent))
	{
		LogError("DispatchSpawn failed for weapon_gnome.");
		RemoveEntity(ent);
		return false;
	}
	TeleportEntity(ent, pos, NULL_VECTOR, NULL_VECTOR);
	return true;
}

/* ------------------------------------------------------------------ */
/*  Helpers                                                            */
/* ------------------------------------------------------------------ */

/**
 * Finds a gnome entity. weapon_gnome is the normal case; a prop_physics
 * with a gnome model is checked as a fallback.
 * @param inLastCheckpoint  only return one inside the END saferoom.
 */
int FindGnome(bool inLastCheckpoint)
{
	return FindGnomeEx(inLastCheckpoint ? GNOME_IN_LAST : GNOME_ANYWHERE);
}

/** @param where  GNOME_ANYWHERE, GNOME_IN_LAST (end saferoom) or GNOME_IN_FIRST (start saferoom). */
int FindGnomeEx(int where)
{
	static const char classes[][] = { "weapon_gnome", "prop_physics" };

	for (int k = 0; k < sizeof(classes); k++)
	{
		int ent = -1;
		while ((ent = FindEntityByClassname(ent, classes[k])) != -1)
		{
			if (k == 1 && !ModelContains(ent, "gnome"))
				continue;

			if (where == GNOME_ANYWHERE)
				return ent;

			float pos[3];
			GetGnomePosition(ent, pos);

			if (where == GNOME_IN_LAST && L4D_IsPositionInLastCheckpoint(pos))
				return ent;
			if (where == GNOME_IN_FIRST && L4D_IsPositionInFirstCheckpoint(pos))
				return ent;
		}
	}
	return -1;
}

void GetGnomePosition(int ent, float pos[3])
{
	// If a survivor is holding him, use the holder's position.
	if (HasEntProp(ent, Prop_Send, "m_hOwner"))
	{
		int owner = GetEntPropEnt(ent, Prop_Send, "m_hOwner");
		if (owner > 0 && owner <= MaxClients && IsClientInGame(owner))
		{
			GetClientAbsOrigin(owner, pos);
			return;
		}
	}
	GetEntPropVector(ent, Prop_Send, "m_vecOrigin", pos);
}

bool ModelContains(int ent, const char[] needle)
{
	if (!HasEntProp(ent, Prop_Data, "m_ModelName"))
		return false;

	char model[PLATFORM_MAX_PATH];
	GetEntPropString(ent, Prop_Data, "m_ModelName", model, sizeof(model));
	return StrContains(model, needle, false) != -1;
}

int FindAnchorSurvivor()
{
	int fallback = -1;
	for (int c = 1; c <= MaxClients; c++)
	{
		if (!IsSurvivorAlive(c))
			continue;

		float pos[3];
		GetClientAbsOrigin(c, pos);
		if (!L4D_IsPositionInFirstCheckpoint(pos))
			continue;

		if (!IsFakeClient(c))
			return c;      // prefer a human
		if (fallback == -1)
			fallback = c;
	}
	return fallback;
}

bool CurrentSurvivorsEarnedIt()
{
	// No humans were recorded (bots only) -> anyone counts.
	if (g_CarryIds.Length == 0)
		return true;

	for (int c = 1; c <= MaxClients; c++)
	{
		if (!IsClientInGame(c) || IsFakeClient(c) || GetClientTeam(c) != TEAM_SURVIVOR)
			continue;

		char id[32];
		if (GetClientAuthId(c, AuthId_Steam2, id, sizeof(id)) && g_CarryIds.FindString(id) != -1)
			return true;
	}
	return false;
}

bool IsSurvivorAlive(int client)
{
	return client > 0 && client <= MaxClients
		&& IsClientInGame(client)
		&& GetClientTeam(client) == TEAM_SURVIVOR
		&& IsPlayerAlive(client);
}

bool IsVersusLike()
{
	return L4D_HasPlayerControlledZombies();
}

/** "Team A"/"Team B" in Versus (by the flipped flag), otherwise "The survivors". */
void GetSurvivorTeamLabel(char[] buffer, int maxlen)
{
	if (!IsVersusLike())
	{
		strcopy(buffer, maxlen, "The survivors");
		return;
	}

	bool flipped = view_as<bool>(GameRules_GetProp("m_bAreTeamsFlipped"));
	strcopy(buffer, maxlen, flipped ? "Team B" : "Team A");
}

/**
 * Shows a gnome message where l4d2_versus_gnome_announce says, and always logs
 * it to the server console. Chat gets the colored text, consoles a plain copy.
 * There is no losing team for these messages, so the losing-team mode sends them
 * to client consoles only.
 */
void ShowMessage(const char[] format, any ...)
{
	char message[254];
	VFormat(message, sizeof(message), format, 2);

	char plain[254];
	strcopy(plain, sizeof(plain), message);
	StripChatColors(plain, sizeof(plain));
	PrintToServer("%s", plain);

	switch (g_cvAnnounce.IntValue)
	{
		case ANNOUNCE_CHAT:
			PrintToChatAll("%s", message);

		case ANNOUNCE_LOSING_TEAM, ANNOUNCE_CONSOLE:
			PrintToConsoleAll("%s", plain);

		case ANNOUNCE_CHAT_AND_CONSOLE:
		{
			PrintToChatAll("%s", message);
			PrintToConsoleAll("%s", plain);
		}
	}
}

/**
 * Announces the applied bonus at the end of the map. In the losing-team mode the
 * losing team gets it in chat, prefixed like say_team, and the winning team in
 * their consoles; a tie goes to consoles only.
 * @param scoreA, scoreB  campaign scores including the bonus.
 */
void ShowAppliedBonus(int scoreA, int scoreB)
{
	char message[254];
	Format(message, sizeof(message), "\x04[Gnome]\x01 Applied gnome bonus - Team A: +%d, Team B: +%d", g_iBonus[0], g_iBonus[1]);

	if (g_cvAnnounce.IntValue != ANNOUNCE_LOSING_TEAM || scoreA == scoreB)
	{
		ShowMessage("%s", message);
		return;
	}

	char plain[254];
	strcopy(plain, sizeof(plain), message);
	StripChatColors(plain, sizeof(plain));
	PrintToServer("%s", plain);

	int losingTeam = GetPhysicalTeam(scoreA < scoreB ? 0 : 1);
	for (int i = 1; i <= MaxClients; i++)
	{
		if (!IsClientInGame(i) || IsFakeClient(i))
			continue;

		int team = GetClientTeam(i);
		if (team == losingTeam)
			PrintToChat(i, "\x01%s %s", losingTeam == TEAM_SURVIVOR ? "(Survivors)" : "(Infected)", message);
		else if (team == TEAM_SURVIVOR || team == TEAM_INFECTED)
			PrintToConsole(i, "%s", plain);
	}
}

/** Maps a logical team (0 = Team A, 1 = Team B) to TEAM_SURVIVOR or TEAM_INFECTED. */
int GetPhysicalTeam(int logicalTeam)
{
	bool flipped = view_as<bool>(GameRules_GetProp("m_bAreTeamsFlipped"));
	return (logicalTeam == 0) == flipped ? TEAM_INFECTED : TEAM_SURVIVOR;
}

// Removes L4D2 chat color codes so a message reads cleanly in a console.
void StripChatColors(char[] buffer, int maxlen)
{
	ReplaceString(buffer, maxlen, "\x01", "");
	ReplaceString(buffer, maxlen, "\x03", "");
	ReplaceString(buffer, maxlen, "\x04", "");
	ReplaceString(buffer, maxlen, "\x05", "");
}

/** Maps where the plugin respawns a carried-over gnome: any map with spawn_first_map, else Dark Carnival 3, 4 and 5. */
bool IsCarryChapter()
{
	if (g_cvSpawnFirstMap.BoolValue)
		return true;

	char map[64];
	GetCurrentMap(map, sizeof(map));
	return StrContains(map, "c2m3", false) == 0
		|| StrContains(map, "c2m4", false) == 0
		|| StrContains(map, "c2m5", false) == 0;
}

bool IsGnomeMap()
{
	if (g_cvSpawnFirstMap.BoolValue)
		return true;

	char map[64];
	GetCurrentMap(map, sizeof(map));
	return StrContains(map, "c2m", false) == 0;
}

void ResetAll()
{
	g_bPendingEarned = false;
	g_bCarryEarned   = false;
	g_PendingIds.Clear();
	g_CarryIds.Clear();
}

/* ------------------------------------------------------------------ */
/*  Debug commands                                                     */
/* ------------------------------------------------------------------ */

public Action Cmd_Status(int client, int args)
{
	ReplyToCommand(client, "[Gnome] pending=%d (%d humans) | carry=%d (%d humans) | gnome exists=%d | in end saferoom=%d",
		g_bPendingEarned, g_PendingIds.Length,
		g_bCarryEarned, g_CarryIds.Length,
		FindGnome(false) != -1, FindGnome(true) != -1);
	return Plugin_Handled;
}

public Action Cmd_Spawn(int client, int args)
{
	if (client < 1 || !IsClientInGame(client))
		return Plugin_Handled;

	float pos[3], ang[3], fwd[3];
	GetClientAbsOrigin(client, pos);
	GetClientEyeAngles(client, ang);
	GetAngleVectors(ang, fwd, NULL_VECTOR, NULL_VECTOR);
	pos[0] += fwd[0] * 64.0;
	pos[1] += fwd[1] * 64.0;
	pos[2] += 8.0;

	ReplyToCommand(client, SpawnGnome(pos) ? "[Gnome] Spawned." : "[Gnome] Spawn failed, see logs.");
	return Plugin_Handled;
}
