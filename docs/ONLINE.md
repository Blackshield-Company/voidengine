# Online: client-server, lockstep, lobbies and the platform interface

Genre Phase 7. Everything here runs on the engine's own UDP transport (`net_udp.odin`) and serialize layer;
the newer pieces extend the older ones (Net_Predict and Net_Link in `netcode.odin`, the rollback session,
`sim_replay.odin` input frames, the AOI grid, `R3D_Lag_Track`) rather than sit beside them. All of it is our own
design on Odin's `core:crypto` and `core:net`; no third-party netcode, crypto or SDK code is used.

| Piece | File(s) | What it is |
|---|---|---|
| Transport | net_udp.odin | connections on one UDP socket, reliable-ordered + unreliable channels, acks, resend, keepalive; Phase 7 adds sealing, a simulated link, a relay, hole punching, simulated NATs and stats |
| Security | net_secure.odin | ChaCha20-Poly1305 on every packet after an X25519 handshake to a pinned server key, connect tokens, a replay window |
| Snapshots | net_snapshot.odin | a snapshot ring, an adaptive interpolation clock, sampling with capped extrapolation, quantised entities |
| Client-server | net_session.odin, netcode.odin | `Net_Cs_Server` / `Net_Cs_Client`: slots, input queues, snapshots with the client's own state, prediction and reconciliation, smoothing, the network overlay |
| Lockstep | lockstep.odin, lockstep_overlay.odin | host-bundled turns of commands, input delay, late commands, desync detection by hash, rejoin with catch-up, the lockstep panel |
| Lobby | net_lobby.odin | lobbies, ready / start with match credentials, host migration, matchmaking by rating, punch coordination, the relay, ping |
| Platform | platform_online.odin | `Online_Backend`: one interface for identity, lobbies, matchmaking, achievements, leaderboards; a working local backend and Steam / EOS stubs |

Starters: `--kind fpsonline` (fps_arena `--online`), `--kind rtsonline` (rts_skirmish `--online`), `--kind moba`,
`--kind autobattler`, `--kind coop`. examples/net_lab drives the lobby side. Every one runs its clients and its
server (or lockstep host) in one process on 127.0.0.1, headless in the tests.

## Client-server netcode

The model for the FPS, the MOBA and co-op: the server owns the world; clients send inputs and draw.

```
srv: Net_Cs_Server
net_cs_server_open(&srv, port, hz = 60, snap_every = 3, lo, hi, &secure, max_clients)
per tick:
    for ev in net_cs_server_poll(&srv, now_ms) { Joined / Left / Game (a reliable game message) }
    for slot: n := net_cs_server_inputs(&srv, slot, buf[:])   // what arrived, in order, through a jitter queue
    step the world with them
    if net_cs_server_snap_due(&srv): net_cs_server_snapshot(&srv, slot, own_bytes, ents, extra_bytes)
    net_cs_server_end_tick(&srv)

cli: Net_Cs_Client
net_cs_client_open_secure(&cli, server_ep, lo, hi, server_pub, token)
per tick:
    net_cs_client_poll(&cli, now_ms)
    net_cs_client_reconcile(&cli, &pred, load, step, pos)   // on a new snapshot: load own state, replay unacked inputs
    f := my_input(); net_cs_client_input(&cli, f); step(&pred, f)   // predict at once
    off := net_smooth_step(&cli.smooth, dt)                  // the visual correction, decaying
    t := net_cs_client_render_time(&cli, now_ms); net_snap_sample(&cli.snaps, t, id, cli.clock.extrap_cap)
```

- **Inputs.** An input is an `Input_Frame` (axes and buttons, the same frame `sim_replay.odin` records). The
  client sends every tick, unreliably, the newest input with the 8 before it (`net_input_pack`), so a lost packet
  costs nothing. The server puts them in a `Net_Input_Queue` per slot: in order, duplicates dropped, a small
  backlog kept so jitter does not starve a tick. When several arrive at once (a burst after a stall) the starters
  move with each of them, as the client predicted, and keep the presses.
- **Snapshots.** Every `snap_every` ticks the server sends each client: the tick and server time, the last input
  sequence it applied for that client (the ack), the client's own state as game bytes, the entities that client
  should draw and game extras. Entities are quantised to 16 bits per axis inside `lo`..`hi` and 16 bits of yaw,
  plus a variable-length integer of game bits (kind, team, health, flags). A snapshot that would not fit the MTU
  is not sent and counted (`unsent`, required 0 in the checks).
- **Area of interest.** The server decides what goes in `ents`. The MOBA filters minions with the AOI grid
  (`aoi.odin`, radius 30 with hysteresis) and keeps the nearest 56; co-op keeps the nearest 56 creatures; the FPS
  sends everyone (eight fighters).
- **Reliable game messages.** `net_cs_server_send_game` / `net_cs_client_send_game` ride the reliable channel of
  the same connection: the auto battler is built on them alone (commands up, state and battles down).
- **Lag compensation.** The client reports its render time with its inputs; the FPS server rewinds the other
  fighters to that time for the shooter's hitscan with `R3D_Lag_Track` (camera_rigs.odin), with the input
  backlog subtracted.

## Snapshot interpolation

`Net_Snap_Buffer` keeps the last snapshots ordered by server tick; late and duplicate ones are dropped.
`Net_Snap_Clock` maps local time to server time from the arrivals and picks the interpolation delay: about two
snapshot intervals plus twice the measured lateness, between 40 and 350 ms, slewed so it never jumps, and a
render time that never runs backwards. `net_snap_sample` interpolates an entity between the two snapshots around
the render time (yaw on the short arc); past the newest it extrapolates from the last velocity up to
`extrap_cap` (0.1 s) and then holds. The overlay counts how many samples were extrapolated.

## Prediction and reconciliation

`Net_Predict` (netcode.odin, since Phase A) keeps the inputs the server has not acknowledged. On a snapshot
the client loads the authoritative own state (the `own` bytes: position, speed, dash timers, dead or down), drops
the acknowledged inputs and re-applies the rest with the game's own step (`player_move`, `hero_move`). The jump
between the old prediction and the new one goes into `Net_Smooth`, which decays it over a few frames; teleports
(respawns, a new round) snap and stay out of the error statistics. Everything the server decides (hits,
abilities, damage, downs) comes back in the snapshot; the client predicts only its own movement.

Exactness is checked, not assumed: every starter's `--seed` run freezes the world for 2.5 s at a fixed time
while the clients stop sending moves; afterwards each client's predicted position must equal the server's
bit for bit (`exact=true`).

## Encryption and the auth handshake

A server made with `net_secure_server_make` (or `_from_seed` for reproducible tests) has a static X25519 key
pair and a token secret. A client needs the server's public key (pinned) and a connect token: match id, client
id and expiry, MACed with the token secret (`net_token_issue` / `net_token_verify`). The lobby issues tokens
when a match starts.

```
Connect: client ephemeral public key + connect token
Accept:  server ephemeral public key + confirmation tag
keys = HKDF-SHA256(salt = c_eph | s_eph, ikm = DH(c_eph, s_eph) | DH(c_eph, s_static))
       -> 32 bytes client->server, 32 bytes server->client
```

Only the holder of the static private key derives the same keys, so a valid confirmation proves the client
reached the real server; the server knows the token came from its issuer. After the handshake every packet is
sealed with ChaCha20-Poly1305: magic, kind and session token stay in clear with a 64-bit counter as associated
data; the nonce is direction | counter. A packet whose tag fails, whose counter was seen (a 64-packet window) or
is older than the window, or for an unknown session is dropped and counted in `rejects` (bad tag, replay, bad
token). The checks require 0 refused packets.

Note: with the pinned compiler, `-debug` builds get the 256-bit SIMD ChaCha20 stream wrong past 48 bytes (the
tag still passes); `NET_CHACHA_IMPL` uses the 128-bit path in debug builds and `test_net_seal_lengths` covers
it.

## Lockstep session

For deterministic simulations where only commands travel (the RTS, any game on the `sim_replay.odin` contract).

```
host: Lockstep_Host; lockstep_host_init(&h, players, delay, wait_ms = 250); lockstep_host_update(&h, now_ms)
peer: Lockstep_Peer; lockstep_peer_init(&p, players, local, delay, turn_ticks, callbacks, hash_every)
per sim tick: lockstep_peer_command(&p, bytes) as orders happen
              if lockstep_peer_tick(&p, now_ms) { the tick ran } else { stalled, waiting for a turn }
transport:    lockstep_peer_flush_udp / lockstep_host_flush_udp, lockstep_*_receive
```

- **Turns.** Commands for turn T are sent when turn T - `delay` executes, so `delay` turns hide the round trip.
  The host bundles a turn once every present player's commands are in, or after `wait_ms`; a late command slides
  into the next open turn. Peers execute only bundled turns, so all of them execute the same commands even when
  someone drops (the host gives an absent player empty commands).
- **Desync detection.** Every `hash_every` turns each peer sends a hash of its state; the host compares and
  reports turn, peer, expected (the majority's) and got to everyone. `rts_skirmish --online --desync-at TURN`
  changes peer B's world on purpose; the lockstep panel shows the report.
- **Rejoin.** A returning peer starts from the initial state; the host sends the turn log and counts it in from
  `delay` turns ahead; `lockstep_peer_catch_up` executes the log as fast as it can.
- **The panel.** `lockstep_overlay_info` / `_draw`: turn, delay, turn time, input latency, ping, stalls and the
  desync report.

rts_skirmish runs one 100 ms turn per tick with two turns of delay; the auto battler is turn based too but
server-authoritative (its battles are replayed on the clients from the two boards and the seed and the hash is
checked against the server's: the lockstep idea applied to one battle).

## Lobby, matchmaking and relay

A `Lobby_Server` runs on any `Net_Udp_Host` (a tool, a dedicated binary, or inside a game); games talk to it with
a `Lobby_Client` on their own host (which can carry game traffic too). Messages ride the reliable channel, sealed
when the lobby has an identity.

- **Lobbies.** `lobby_client_create / list / join / leave / ready / start`. When the host leaves, the next
  member in join order hosts (`migrations`); the last one out closes it.
- **Credentials.** On start the lobby makes the match's identity: the host member gets the game server's key
  pair and token secret, everyone gets the public key, a connect token naming them, the host's public and local
  endpoints and a shared match seed. The test opens a sealed game connection with them.
- **Matchmaking.** `lobby_client_queue(mode, size)` with a rating. The oldest waiting player is matched with the
  nearest ratings inside a window of `LOBBY_WINDOW` (100) that grows by `LOBBY_WINDOW_GROW` (100) a second of
  waiting; a match becomes a started lobby. Players 400 apart are matched after about 3 s.
- **Ping.** `lobby_client_ping` / the Pong event.

## NAT traversal and relay fallback

The lobby sees each client's public endpoint (where its packets come from) and is told its local one.
`lobby_client_punch(peer)` makes the lobby send both peers each other's endpoints and a nonce;
`net_udp_punch` then sends probes to both endpoints until one of the peer's probes arrives (event `Punched`) or
gives up (`Punch_Failed`). If punching fails the peers connect through the lobby's relay:
`net_udp_connect_relayed[_secure](host, lobby_ep, lobby_relay_id(peer))`. Every lobby client is registered at the
relay under its id (`Relay_Bind` registers another socket of the same address under id * 16 + sub). A relayed
connection is otherwise a normal connection and, when secure, sealed end to end: the relay forwards bytes it
cannot read (the test taps the relay and checks the plaintext never appears).

For tests `Net_Udp_Host.nat` simulates a NAT's inbound filter: `Cone` accepts only endpoints we sent to (so
an unsolicited connect fails and a punch opens it), `Symmetric` accepts only `nat_open` endpoints (punching fails,
the relay works). Real NATs (port allocation, timeouts, hairpinning) are not simulated.

## The platform backend interface and its stubs

```
b := online_backend_local(&host, lobby_ep, "Ada", 1200, save_path)   // or online_backend_steam(), online_backend_eos()
online_init(&b)                       // .Pending until Signed_In arrives
for e in online_update(&b, now_ms) { Signed_In, Lobby_List, Lobby_Updated, Lobby_Closed, Matched, Match_Started, Error, Disconnected }
online_create_lobby / online_list_lobbies / online_join_lobby / online_leave_lobby / online_set_ready / online_start_match
online_find_match(&b, mode, size) / online_cancel_match
online_match(&b) -> (Lobby_Start, ok)  // the credentials once Match_Started
online_unlock_achievement(&b, id); online_submit_score(&b, board, score)
```

The **local** backend works: it is the engine's lobby server through a `Lobby_Client`, achievements and best
scores in memory and in a file when given a path. The **Steam** and **EOS** backends are stubs: every call returns
`.Unavailable` and `online_update` returns nothing. No SDK is downloaded, linked or called and no account, app id
or key exists in this repository. Whoever ships on a store wires a real backend in their game repository; the
calls each entry would map to (from the SDKs' public documentation, not verified here):

| Interface | Steamworks | Epic Online Services |
|---|---|---|
| init / user | `SteamAPI_Init`, `SteamUser()->GetSteamID`, `SteamFriends()->GetPersonaName` | `EOS_Platform_Create`, `EOS_Auth_Login` / `EOS_Connect_Login` |
| update | `SteamAPI_RunCallbacks` | `EOS_Platform_Tick` |
| list / create / join / leave lobby | `ISteamMatchmaking::RequestLobbyList`, `CreateLobby`, `JoinLobby`, `LeaveLobby` | `EOS_LobbySearch_Find`, `EOS_Lobby_CreateLobby`, `EOS_Lobby_JoinLobby`, `EOS_Lobby_LeaveLobby` |
| set ready | `SetLobbyMemberData("ready")` | `EOS_Lobby_UpdateLobby` (a member attribute) |
| start match | `SetLobbyGameServer` / `SetLobbyData` | `EOS_Lobby_UpdateLobby` (a lobby attribute), `EOS_P2P` or a session |
| find / cancel match | lobby list filters (`AddRequestLobbyListNumericalFilter`) | `EOS_Sessions` / lobby search parameters |
| achievement | `ISteamUserStats::SetAchievement`, `StoreStats` | `EOS_Achievements_UnlockAchievements` |
| score | `FindOrCreateLeaderboard`, `UploadLeaderboardScore` | `EOS_Stats_IngestStat` (leaderboards read from stats) |

The game connection itself stays on the engine transport in every case (direct, punched or relayed).

## The starters

| Kind | Model | Clients in the check | Net details |
|---|---|---|---|
| `fpsonline` (fps_arena `--online`) | client-server, 60 Hz, snapshots at 30 Hz | 2 clients (you and a bot client) + 2 server bots | own movement and weapon predicted, others interpolated, lag compensation, tracers / rockets / pickups in the extras, a round byte |
| `rtsonline` (rts_skirmish `--online`) | lockstep, 100 ms turns, delay 2 | 2 peers over UDP | orders encoded (kind, point, target, unit ids), per-turn hashes, `--desync-at` |
| `moba` | client-server, 60 Hz, 20 Hz snapshots, AOI | 2 clients (you and a bot teammate) + 2 server bots | own hero movement predicted, minions AOI-filtered (nearest 56), abilities from data/abilities.json resolved on the server |
| `autobattler` | server-authoritative, turn based over reliable messages | 2 clients (you and a bot client) + 2 server bots | commands up, state down; each client replays its battle from the boards and the seed and checks the hash (mismatches counted, required 0) |
| `coop` | client-server, 60 Hz, 20 Hz snapshots | 3 clients (you and two bot clients) | own movement and dash predicted; `--couch` makes client 1 a second local player on the keypad |

Each starter has Title / Pause / Settings / Controls, a result screen with Play again, `--seed` (the good pilot
wins and a rerun is identical, the bad pilot loses, the exactness check, the scripted input check through the
bindings), `--sweep`, `--bench` (the RTT x loss matrix), `--shot` with `--menu` / `--result` / `--net-stats`, and
starter-menu tests that play whole matches with 2-3 headless clients against the local server.

## Measurements

Release builds (`-o:speed`), AMD Ryzen 7 9800X3D (16 threads), 31 GiB, Linux, offscreen (`SDL_VIDEODRIVER=offscreen`,
no window). Loopback UDP with the simulated link on every socket (one-way latency = RTT / 2, jitter = RTT / 20,
loss as given). The full tables are in the notes (measurements.txt); the summary:

**Prediction and reconciliation** (60 s of a match, `--bench`; corrections = snapshots whose own state differed
from the prediction, summed over the clients; error = the corrected distance in metres / map units):

| Starter (clients) | RTT 50 / 100 / 200 ms, 0 % loss | 5 % loss | 20 % loss |
|---|---|---|---|
| fpsonline (2) | 4 / 3 / 4 corrections, mean 0.21 / 0.39 / 0.61 m | 9 / 9 / 8, mean 0.26 / 0.23 / 0.38 m, max 1.01 m | 15 / 16 / 15, mean 0.10 / 0.11 / 0.21 m, max 0.85 m |
| moba (2) | 4 / 4 / 4, mean 0.27 / 0.40 / 0.63 | 9 / 8 / 8, mean 0.23 / 0.30 / 0.44 | 13 / 12 / 15, mean 0.23 / 0.24 / 0.27, max 0.92 |
| coop (3) | 0 / 0 / 0 | 2 / 2 / 2, mean 0.10 | 2 / 2 / 2, mean 0.10 |

After every quiet phase the prediction equals the server exactly (`exact=true` in all 27 runs). Most corrections
come from collisions the client does not predict against moving bodies (fighters, heroes); co-op players do
not collide with creatures, so its prediction is almost always right.

**Interpolation delay** (adaptive): FPS 68 ms at 0 % loss, 82 ms at 20 % (30 Hz snapshots); MOBA and co-op
100 ms at 0 %, 107-110 ms at 5 %, 124-129 ms at 20 % (20 Hz snapshots). It follows jitter and loss, not latency.
Extrapolated samples: 0 % without loss, 0.1-0.3 % at 5 %, 1.1-1.8 % at 20 %.

**Bandwidth per client** (UDP payload incl. headers and tags): FPS 6.5-7.8 kB/s up (input every tick with
redundancy), 17-22 kB/s down (30 Hz, eight fighters, tracers, rockets); MOBA 7.8 up, 5.2-6.2 down (20 Hz, 11-12
entities a snapshot on average, at most 25 after the AOI filter, largest snapshot 477 B); co-op 7.8 up, 3.1-3.9
down (largest snapshot 291 B); auto battler 0.19 kB/s each way (commands and state only).

**Lockstep** (rts_skirmish `--online --bench`, two peers over UDP, 100 ms turns, delay 2): turn time 100 ms and
input latency 200 ms at 50-100 ms RTT without loss; 107 / 214 ms at 50 ms and 5 %; 131 / 262 ms at 50 ms and
20 %; at 200 ms RTT the round trip exceeds the two-turn delay: 158 / 317 ms without loss, 226 / 453 ms at 20 %.
Hashes equal on both peers in all nine runs; about 1.1-1.35 kB/s per peer. The planted desync is found at its
turn and peer.

**Auto battler commands** (round trip of a command to its state): 100 / 167 / 267 ms at 50 / 100 / 200 ms RTT
without loss, 208 / 362 / 424 ms at 20 % loss (reliable resend); 0 replay mismatches in every run.

**Lobby, matchmaking and relay on loopback** (net_lab `--bench --reps 200`, wall clock, busy polling, no
simulated latency; median / p95): lobby ping 10 / 13 us; create to state 10 / 14 us; join seen by both 13 / 18 us;
ready seen by the host 13 / 17 us; start to both started 33 / 47 us; a 1v1 matched and started 36 / 44 us; punch
through cone NATs 28 / 36 us; a sealed connection through the relay 150 / 244 us (handshake included); a reliable
message round trip 11 / 14 us direct and 23 / 27 us relayed.

**Server step cost** (release, average per 60 Hz tick with the clients in the same process): fps 15-24 us,
MOBA 7-8 us (four heroes, up to 46 minions, AOI), co-op 6-7 us (up to 20 creatures), auto battler 1 us; the
lockstep RTS 5-59 us per peer tick (the whole simulation, lower when stalled).

## Vulkan

The netcode, lockstep, lobby and platform layers are renderer-independent. The MOBA, auto battler, co-op and
net lab draw with the SDL 2D renderer and the engine UI like the other 2D starters. fps_arena and rts_skirmish
online use the same renderer as offline (OpenGL 3.3; their Vulkan status is unchanged, docs/VULKAN-PORT.md);
the network and lockstep panels are UI and draw on either backend's UI path.

## Gaps

- No dedicated-server binary or headless server mode for the starters: the server runs inside the player's
  process (a listen server); the lobby server runs inside net_lab and the tests.
- No delta compression against acked baselines; snapshots are full (quantised) every time. Bandwidth is small at
  these entity counts (see Measurements) but grows linearly.
- No congestion control or bandwidth budget per client beyond the AOI cap and the MTU check.
- Prediction covers own movement only; hits, abilities and shots are not predicted (no client-side hit effects
  before the server confirms).
- NAT traversal is tested against simulated cone and symmetric filters on loopback only; no real NAT, no IPv6,
  no TURN-style relay allocation (the relay is the lobby's own socket), no relay bandwidth limits.
- Matchmaking is one rating number with a widening window: no teams by party, regions, latency or roles.
- Lobby state is in memory: no persistence, accounts or reconnection to a lobby after a lobby server restart.
- Steam and EOS are stubs; nothing is verified against a real SDK.
- Seats are fixed per match (no drop-in / drop-out mid match in the client-server starters); the lockstep session
  supports rejoin, rts_skirmish does not expose it in its UI.
- Cheating: the server is authoritative for outcomes, but there is no rate or speed validation of client inputs
  beyond clamping, and no encryption of the lockstep RTS (its UDP is plain; the session works over the sealed
  transport if the game opens it secure).
- MMO: zone sharding, persistence and a rendering MMO client are still not done (examples/mmo_server is the
  headless slice; the MOBA shows the AOI filter driving a real client).
