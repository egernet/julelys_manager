// Julelys web: chat with Claude to write sequences, preview them in the browser
// and send them to the lights through the manager's unix socket.
//
// Runs next to JulelysManager. Plain node:http, no framework; Node >= 22.18 runs
// this file directly (type stripping), so only erasable TypeScript is used.

import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { connect } from "node:net";
import { createSocket } from "node:dgram";
import { readFile, writeFile, mkdir, rename, stat, unlink } from "node:fs/promises";
import { createHash, randomBytes, scrypt as scryptCb, timingSafeEqual, type ScryptOptions } from "node:crypto";
import { join, extname, normalize } from "node:path";
import { homedir } from "node:os";
import { query } from "@anthropic-ai/claude-agent-sdk";

const PORT = Number(process.env.JULELYS_WEB_PORT ?? 8080);
const SOCKET = process.env.JULELYS_SOCKET ?? "/tmp/julelys.sock";
const MODEL = process.env.JULELYS_MODEL ?? "claude-sonnet-5-5";
const PUBLIC_DIR = join(import.meta.dirname, "public");
// The board's address: JULELYS_BOARD_HOST, else the --host the manager service streams to.
const BOARD_PORT = 2412;
// The manager's data (sequences, playlists). On the Pi the web page runs as its
// own user and reaches the manager's directory through JULELYS_DATA_DIR.
const DATA_DIR = process.env.JULELYS_DATA_DIR ?? join(homedir(), "Julelys");
// The web page's own state: Claude sessions, the Claude token and the admin code
// hash. On the Pi only the web page's user can read this directory.
const STATE_DIR = process.env.JULELYS_WEB_STATE_DIR ?? DATA_DIR;
// Claude sessions are stored per working directory, so keep them out of the way.
const SESSION_DIR = join(STATE_DIR, "web-sessions");

// ------------------------------------------------------------------ board ---

let boardHost: string | undefined = process.env.JULELYS_BOARD_HOST;

async function findBoardHost(): Promise<string | undefined> {
  if (boardHost) return boardHost;
  try {
    const unit = await readFile("/etc/systemd/system/julelys.service", "utf8");
    boardHost = /--host\s+(\S+)/.exec(unit)?.[1];
  } catch { /* not on the VM */ }
  return boardHost;
}

/**
 * Asks the board for its status ("JLST" on the stream port; the firmware
 * answers with a line of JSON). Firmware without the request never answers,
 * so a timeout says "no status", not that the board is gone.
 */
async function boardStatus(): Promise<Json> {
  const host = await findBoardHost();
  if (!host) return { online: false, error: "Boardets adresse er ukendt (JULELYS_BOARD_HOST)" };
  return new Promise((resolve) => {
    const sock = createSocket("udp4");
    const done = (result: Json) => {
      clearTimeout(timer);
      sock.close();
      resolve({ host, ...result });
    };
    const timer = setTimeout(() => done({ online: false, error: "Boardet svarer ikke på statusforespørgsel" }), 1500);
    sock.on("message", (msg) => {
      try {
        done({ online: true, ...JSON.parse(msg.toString("utf8")) });
      } catch {
        done({ online: false, error: "Ugyldigt svar fra boardet" });
      }
    });
    sock.on("error", (err) => done({ online: false, error: err.message }));
    sock.send(Buffer.from("JLST"), BOARD_PORT, host);
  });
}

// ---------------------------------------------------------------- manager ---

type Json = Record<string, unknown>;

/** Sends one request to the manager and returns its JSON reply. */
function manager(request: Json): Promise<Json> {
  return new Promise((resolve, reject) => {
    const socket = connect(SOCKET);
    const chunks: Buffer[] = [];
    socket.setTimeout(5000, () => socket.destroy(new Error("Manageren svarer ikke")));
    socket.on("connect", () => socket.write(JSON.stringify(request) + "\n"));
    socket.on("data", (chunk) => chunks.push(chunk));
    socket.on("error", (err) => reject(new Error(`Kan ikke tale med manageren: ${err.message}`)));
    socket.on("end", () => {
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")));
      } catch {
        reject(new Error("Ugyldigt svar fra manageren"));
      }
    });
  });
}

// ----------------------------------------------------------------- claude ---

function systemPrompt(width: number, height: number): string {
  return `Du skriver lyssekvenser i JavaScript til et juletræ med LED-lyskæder.

Træet: ${width} lyskæder med ${height} RGB-LED'er hver. Kæderne hænger fra toppen af en
stang og spredes ud som en kegle, så de danner et juletræ set udefra.

Koordinater:
- x = LED'ens nummer langs kæden: 0 er nederst ved jorden, ${height - 1} er i toppen.
- y = kædens nummer, 0 .. ${width - 1}, rundt om træet.

API (det er alt, der findes - ingen DOM, ingen setTimeout, ingen async/await):
- setPixelColor(r, g, b, w, x, y)  sætter én LED. Værdier 0-255. w lægges oven i r, g og b.
- updatePixels()                    viser det, der er sat, som ét billede.
- delay(ms)                         venter synkront.
- matrix.width (= ${width}) og matrix.height (= ${height}).
- Math og almindelig JavaScript virker.

Regler for koden:
- Skriv en fast løkke over frames: sæt alle LED'er, kald updatePixels(), og derefter delay(20-50).
- Scriptet skal slutte af sig selv efter 20-60 sekunder (fx en for-løkke over et antal frames).
  Det bliver startet forfra automatisk, og sekvenser kører på skift med andre.
- Brug en clamp-funktion, så farver altid er heltal mellem 0 og 255.
- Hold lysstyrken moderat: samlet set højst omkring 40 % af fuld hvid på alle LED'er,
  ellers bliver strømforbruget for stort. Enkelte LED'er må gerne være klare.
- Brug matrix.width og matrix.height i stedet for faste tal.
- Pixels bevarer deres farve, til de sættes igen, så sæt alle LED'er i hver frame.

Svar på dansk. Skriv kort, hvad sekvensen gør, og giv derefter præcis én komplet
kodeblok i \`\`\`javascript. De to første linjer i koden skal være:
// Navn: <kort navn på dansk>
// Beskrivelse: <én sætning>
Når brugeren beder om ændringer, så giv hele den opdaterede kode igen, ikke kun et uddrag.`;
}

/** Maps the browser's chat id to the Claude session, so follow-ups resume it. */
const sessions = new Map<string, string>();

async function chat(res: ServerResponse, body: Json): Promise<void> {
  const chatId = String(body.chatId ?? "");
  const message = String(body.message ?? "").trim();
  const code = typeof body.code === "string" ? body.code : "";
  if (!chatId || !message) return sendJson(res, 400, { error: "chatId og message mangler" });

  const status = await manager({ cmd: "getStatus" }).catch(() => ({} as Json));
  const width = Number(status.matrixWidth ?? 4);
  const height = Number(status.matrixHeight ?? 125);

  // The browser sends the code when it was changed outside this chat (loaded
  // from the lights or edited by hand), so Claude works from what is on screen.
  const prompt = code
    ? `Her er den kode, der vises lige nu:\n\`\`\`javascript\n${code}\n\`\`\`\n\n${message}`
    : message;

  res.writeHead(200, {
    "Content-Type": "text/event-stream; charset=utf-8",
    "Cache-Control": "no-cache",
    Connection: "keep-alive",
  });
  const send = (event: Json) => res.write(`data: ${JSON.stringify(event)}\n\n`);

  const abort = new AbortController();
  res.on("close", () => abort.abort());

  try {
    await mkdir(SESSION_DIR, { recursive: true });
    const resume = sessions.get(chatId);
    for await (const msg of query({
      prompt,
      options: {
        model: MODEL,
        systemPrompt: systemPrompt(width, height),
        tools: [],
        settingSources: [],
        maxTurns: 1,
        permissionMode: "dontAsk",
        includePartialMessages: true,
        cwd: SESSION_DIR,
        resume,
        abortController: abort,
        env: await claudeEnv(),
      },
    })) {
      if (msg.type === "stream_event") {
        const event = msg.event;
        if (event.type === "content_block_delta" && event.delta.type === "text_delta") {
          send({ type: "text", text: event.delta.text });
        }
      } else if (msg.type === "result") {
        sessions.set(chatId, msg.session_id);
        if (msg.subtype === "success") {
          send({ type: "done", text: msg.result });
        } else {
          send({ type: "error", error: `Claude stoppede: ${msg.subtype}` });
        }
      }
    }
  } catch (err) {
    if (!abort.signal.aborted) send({ type: "error", error: errorText(err) });
  }
  res.end();
}

// ------------------------------------------------------------------ deploy ---

/** True when the manager lists the name but has no custom code for it. */
async function isBuiltIn(name: string): Promise<boolean> {
  const list = await manager({ cmd: "getSequences" });
  const known = ((list.sequences as Json[] | undefined) ?? []).some((s) => s.name === name);
  if (!known) return false;
  const seq = await manager({ cmd: "getSequenceCode", sequenceName: name });
  return seq.isCustom !== true;
}

/** The first free name: "Nordlys", then "Nordlys (2)", "Nordlys (3)"... */
async function freeName(wanted: string): Promise<string> {
  const list = await manager({ cmd: "getSequences" });
  const taken = new Set(((list.sequences as Json[] | undefined) ?? []).map((s) => String(s.name)));
  if (!taken.has(wanted)) return wanted;
  const base = wanted.replace(/ \(\d+\)$/, "");
  for (let n = 2; ; n++) {
    const candidate = `${base} (${n})`;
    if (!taken.has(candidate)) return candidate;
  }
}

/**
 * Saves a sequence on the manager and starts it, alone or added to the
 * rotation. A sequence that already exists is never overwritten: the new one
 * gets the next free name ("Nordlys (2)"). `replace: true` (the browser sends
 * it for the sequence it opened or saved itself) updates an existing custom
 * sequence, and sending the same code again under its name makes no copy.
 * `saveAs: true` always makes a new sequence.
 */
async function deploy(body: Json): Promise<Json> {
  const wanted = String(body.name ?? "").trim();
  const description = String(body.description ?? "").trim() || wanted;
  const code = String(body.code ?? "");
  const mode = body.mode === "add" ? "add" : body.mode === "save" ? "save" : "only";
  if (!wanted || !code) throw new Error("Navn og kode mangler");

  let name = wanted;
  let updated = false;
  const existing = await manager({ cmd: "getSequenceCode", sequenceName: wanted });
  if (body.saveAs !== true && existing.isCustom === true && existing.jsCode === code) {
    // Unchanged (sent twice, or reopened and sent): run it, no copy.
    updated = true;
  } else if (body.replace === true && existing.isCustom === true) {
    const result = await manager({
      cmd: "updateSequence", sequenceName: name, sequenceDescription: description, jsCode: code,
    });
    if (result.status === "error") throw new Error(String(result.error));
    updated = true;
  } else {
    // getSequenceCode says isCustom false both for built-ins and for unknown names,
    // so freeName looks in the list: a built-in name also gets a number.
    name = await freeName(wanted);
    const created = await manager({
      cmd: "createSequence", sequenceName: name, sequenceDescription: description, jsCode: code,
    });
    if (created.status !== "created") throw new Error(String(created.error ?? "Kunne ikke gemme"));
  }

  if (mode === "save") return { ok: true, name, renamed: name !== wanted, updated };
  let names = [name];
  if (mode === "add") {
    // Adding while the tree is off continues the rotation from before "Sluk".
    const active = await rotation();
    names = active.includes(name) ? active : [...active, name];
  }
  await manager({ cmd: "runSequences", names });
  return { ok: true, name, renamed: name !== wanted, active: names };
}

// --------------------------------------------------------------- playlists ---

type Playlist = { name: string; sequences: string[] };
const PLAYLIST_FILE = join(DATA_DIR, "web-playlists.json");

async function loadPlaylists(): Promise<Playlist[]> {
  try {
    const data = JSON.parse(await readFile(PLAYLIST_FILE, "utf8"));
    return Array.isArray(data)
      ? data.filter((p) => p && typeof p.name === "string").map((p) => ({
          name: String(p.name),
          sequences: Array.isArray(p.sequences) ? p.sequences.map(String) : [],
        }))
      : [];
  } catch {
    return [];
  }
}

async function storePlaylists(lists: Playlist[]): Promise<void> {
  await mkdir(DATA_DIR, { recursive: true });
  // Write to a temporary file first so a crash never leaves half a file.
  const tmp = PLAYLIST_FILE + ".tmp";
  await writeFile(tmp, JSON.stringify(lists, null, 2));
  await rename(tmp, PLAYLIST_FILE);
}

/** Creates or replaces a playlist. `oldName` renames one. */
async function savePlaylist(body: Json): Promise<Json> {
  const name = String(body.name ?? "").trim();
  const oldName = String(body.oldName ?? name).trim();
  const sequences = (Array.isArray(body.sequences) ? body.sequences.map(String) : []).filter((n) => n && n !== OFF);
  if (!name) throw new Error("Playlisten mangler et navn");
  if (!sequences.length) throw new Error("Playlisten er tom");
  const lists = await loadPlaylists();
  if (name !== oldName && lists.some((p) => p.name === name)) throw new Error(`Der findes allerede en playliste der hedder "${name}"`);
  const i = lists.findIndex((p) => p.name === oldName);
  if (i >= 0) lists[i] = { name, sequences };
  else lists.push({ name, sequences });
  await storePlaylists(lists);
  return { ok: true, playlists: lists };
}

/**
 * Deletes a custom sequence on the manager (built-ins are refused there) and
 * takes it out of the playlists. The manager also drops it from the rotation.
 */
async function deleteSequence(body: Json): Promise<Json> {
  const name = String(body.name ?? "").trim();
  if (!name) throw new Error("Navnet mangler");
  const result = await manager({ cmd: "deleteSequence", sequenceName: name });
  if (result.status !== "deleted") {
    const builtIn = /built in or does not exist/.test(String(result.error));
    throw new Error(builtIn ? `“${name}” er indbygget eller findes ikke; kun egne sekvenser kan slettes` : String(result.error ?? "Kunne ikke slette"));
  }
  const lists = await loadPlaylists();
  if (lists.some((p) => p.sequences.includes(name))) {
    await storePlaylists(lists.map((p) => ({ ...p, sequences: p.sequences.filter((n) => n !== name) })));
  }
  return { ok: true, name };
}

async function deletePlaylist(body: Json): Promise<Json> {
  const name = String(body.name ?? "");
  const lists = (await loadPlaylists()).filter((p) => p.name !== name);
  await storePlaylists(lists);
  return { ok: true, playlists: lists };
}

/** Plays a playlist: its sequences become the rotation (each gets the manager's slot time). */
async function playPlaylist(body: Json): Promise<Json> {
  const playlist = (await loadPlaylists()).find((p) => p.name === String(body.name ?? ""));
  if (!playlist) throw new Error("Playlisten findes ikke");
  const list = await manager({ cmd: "getSequences" });
  const known = new Set(((list.sequences as Json[] | undefined) ?? []).map((s) => String(s.name)));
  const names = playlist.sequences.filter((n) => known.has(n));
  if (!names.length) throw new Error("Ingen af playlistens sekvenser findes længere");
  await manager({ cmd: "runSequences", names });
  return { ok: true, active: names, missing: playlist.sequences.filter((n) => !known.has(n)) };
}

// ------------------------------------------------------------------- power ---

/** The all-black sequence. It never belongs in a rotation. */
const OFF = "Sluk";
const BEFORE_OFF_FILE = join(DATA_DIR, "web-before-off.json");

async function activeSequences(): Promise<string[]> {
  const status = await manager({ cmd: "getStatus" });
  return ((status.activeSequences as string[] | undefined) ?? []).filter((n) => n !== OFF);
}

/** What is running now, or what ran before the tree was switched off. */
async function rotation(): Promise<string[]> {
  const active = await activeSequences();
  if (active.length) return active;
  try {
    const saved = JSON.parse(await readFile(BEFORE_OFF_FILE, "utf8"));
    return Array.isArray(saved) ? saved.map(String).filter((n) => n !== OFF) : [];
  } catch {
    return [];
  }
}

async function power(on: boolean): Promise<Json> {
  if (on) {
    const names = await rotation();
    if (!names.length) throw new Error("Der er ingen tidligere sekvenser at tænde med");
    await manager({ cmd: "runSequences", names });
    return { ok: true, active: names };
  }
  const active = await activeSequences();
  if (active.length) await writeFile(BEFORE_OFF_FILE, JSON.stringify(active));
  await manager({ cmd: "runSequences", names: [OFF] });
  return { ok: true, active: [OFF] };
}

// ------------------------------------------------------------------ admin ---
//
// The Claude token can be replaced from the page, guarded by an admin code that
// is only ever set over SSH (`--set-admin-code`). The token is write-only: no
// request returns it or any part of it, and it is never logged.

const TOKEN_FILE = join(STATE_DIR, "claude-token");
const ADMIN_FILE = join(STATE_DIR, "admin-code");
const TOKEN_PATTERN = /^sk-ant-oat01-[A-Za-z0-9_-]{40,400}$/;
const MAX_FAILURES = 5;
const LOCK_MS = 15 * 60 * 1000;

let failures = 0;
let lockedUntil = 0;

/** The token from the token file, else from the environment (older setups). */
async function claudeToken(): Promise<string | undefined> {
  try {
    const token = (await readFile(TOKEN_FILE, "utf8")).trim();
    if (token) return token;
  } catch { /* no file yet */ }
  return process.env.CLAUDE_CODE_OAUTH_TOKEN || undefined;
}

async function claudeEnv(): Promise<Record<string, string>> {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (value !== undefined) env[key] = value;
  }
  delete env.CLAUDE_CODE_OAUTH_TOKEN;
  const token = await claudeToken();
  if (token) env.CLAUDE_CODE_OAUTH_TOKEN = token;
  env.CLAUDE_AGENT_SDK_CLIENT_APP = "julelys-web/1.0";
  return env;
}

function scrypt(password: string, salt: Buffer, length: number, options: ScryptOptions): Promise<Buffer> {
  return new Promise((resolve, reject) =>
    scryptCb(password, salt, length, options, (err, key) => (err ? reject(err) : resolve(key))));
}

const SCRYPT = { N: 1 << 15, r: 8, p: 1, maxmem: 64 * 1024 * 1024 };

async function hashCode(code: string): Promise<string> {
  const salt = randomBytes(16);
  const key = await scrypt(code, salt, 32, SCRYPT);
  return `scrypt$${SCRYPT.N}$${SCRYPT.r}$${SCRYPT.p}$${salt.toString("base64")}$${key.toString("base64")}`;
}

async function checkCode(code: string, file = ADMIN_FILE): Promise<boolean> {
  let stored: string;
  try {
    stored = (await readFile(file, "utf8")).trim();
  } catch {
    return false;
  }
  const [kind, n, r, p, salt, key] = stored.split("$");
  if (kind !== "scrypt" || !salt || !key) return false;
  const expected = Buffer.from(key, "base64");
  const actual = await scrypt(code, Buffer.from(salt, "base64"), expected.length,
    { N: Number(n), r: Number(r), p: Number(p), maxmem: SCRYPT.maxmem });
  return timingSafeEqual(actual, expected);
}

/** Writes a secret file readable only by this user, replacing it atomically. */
async function writeSecret(file: string, content: string): Promise<void> {
  await mkdir(STATE_DIR, { recursive: true, mode: 0o700 });
  const tmp = `${file}.${randomBytes(6).toString("hex")}.tmp`;
  try {
    await writeFile(tmp, content, { mode: 0o600, flag: "wx" });
    await rename(tmp, file);
  } catch (err) {
    await unlink(tmp).catch(() => {});
    throw err;
  }
}

async function exists(file: string): Promise<boolean> {
  return stat(file).then(() => true, () => false);
}

async function tokenStatus(): Promise<Json> {
  const fromFile = await stat(TOKEN_FILE).catch(() => undefined);
  return {
    adminCodeSet: await exists(ADMIN_FILE),
    tokenSet: Boolean(fromFile) || Boolean(process.env.CLAUDE_CODE_OAUTH_TOKEN),
    updatedAt: fromFile?.mtime.toISOString(),
  };
}

/** Only accept the form from the page itself, not from another site in the same browser. */
function sameOrigin(req: IncomingMessage): boolean {
  const origin = req.headers.origin;
  if (!origin) return false;
  try {
    return new URL(origin).host === req.headers.host;
  } catch {
    return false;
  }
}

async function setToken(req: IncomingMessage, res: ServerResponse): Promise<void> {
  if (!sameOrigin(req)) return sendJson(res, 403, { error: "Afvist" });
  const now = Date.now();
  if (now < lockedUntil) {
    const minutes = Math.ceil((lockedUntil - now) / 60000);
    return sendJson(res, 429, { error: `For mange forkerte koder. Prøv igen om ${minutes} min.` });
  }
  if (!(await exists(ADMIN_FILE))) {
    return sendJson(res, 403, { error: "Der er ikke sat en admin-kode. Den sættes over SSH." });
  }
  const body = await readBody(req, 4096);
  const code = typeof body.code === "string" ? body.code : "";
  const token = typeof body.token === "string" ? body.token.trim() : "";

  if (!code || !(await checkCode(code))) {
    failures += 1;
    console.warn(`⚠️ Wrong admin code for the Claude token (${failures}/${MAX_FAILURES}) from ${req.socket.remoteAddress}`);
    if (failures >= MAX_FAILURES) {
      failures = 0;
      lockedUntil = Date.now() + LOCK_MS;
      console.warn("⚠️ Token form locked for 15 minutes");
    }
    return sendJson(res, 403, { error: "Forkert admin-kode" });
  }
  failures = 0;

  if (!TOKEN_PATTERN.test(token)) {
    return sendJson(res, 400, { error: "Det ligner ikke et token fra `claude setup-token` (sk-ant-oat01-…)" });
  }
  await writeSecret(TOKEN_FILE, token + "\n");
  sessions.clear();
  console.log(`🔑 Claude token replaced from ${req.socket.remoteAddress}`);
  return sendJson(res, 200, { ok: true, ...(await tokenStatus()) });
}

/**
 * `node server.ts --set-admin-code` / `--set-login-code`: reads the new code
 * from stdin (run over SSH). A new login code logs every device out.
 */
async function setCodeFromStdin(file: string, what: string): Promise<void> {
  const chunks: Buffer[] = [];
  for await (const chunk of process.stdin) chunks.push(chunk as Buffer);
  const code = Buffer.concat(chunks).toString("utf8").replace(/\r?\n$/, "");
  if (code.length < 8) {
    console.error(`The ${what} must be at least 8 characters.`);
    process.exit(1);
  }
  await writeSecret(file, (await hashCode(code)) + "\n");
  console.log(`${what[0].toUpperCase()}${what.slice(1)} saved in ${file}.`);
}

// ------------------------------------------------------------------ login ---
//
// The whole page needs the family code (set over SSH with --set-login-code).
// Until one is set the page stays locked. A login is a random session id in an
// HttpOnly, SameSite=Strict cookie; only its hash is kept, in SESSIONS_FILE, so
// a restart keeps devices logged in. Every session belongs to one version of
// the code: setting a new code logs everyone out.

const LOGIN_FILE = join(STATE_DIR, "login-code");
const SESSIONS_FILE = join(STATE_DIR, "login-sessions.json");
const COOKIE = "julelys_session";
const SESSION_MS = 30 * 24 * 60 * 60 * 1000;
const NO_LOGIN = process.env.JULELYS_WEB_NO_LOGIN === "1";   // local development only

type Session = { expires: number; code: string };
let loginSessions: Record<string, Session> | undefined;

const sha256 = (text: string) => createHash("sha256").update(text).digest("hex");

/** Identifies the current login code, so sessions from an older code stop working. */
async function loginCodeId(): Promise<string | undefined> {
  try {
    return sha256((await readFile(LOGIN_FILE, "utf8")).trim()).slice(0, 16);
  } catch {
    return undefined;
  }
}

async function loadSessions(): Promise<Record<string, Session>> {
  if (!loginSessions) {
    try {
      loginSessions = JSON.parse(await readFile(SESSIONS_FILE, "utf8"));
    } catch {
      loginSessions = {};
    }
  }
  return loginSessions!;
}

async function saveSessions(): Promise<void> {
  const now = Date.now();
  const all = await loadSessions();
  for (const [id, s] of Object.entries(all)) if (s.expires < now) delete all[id];
  await writeSecret(SESSIONS_FILE, JSON.stringify(all));
}

function cookieValue(req: IncomingMessage): string | undefined {
  for (const part of (req.headers.cookie ?? "").split(";")) {
    const [name, ...rest] = part.trim().split("=");
    if (name === COOKIE) return rest.join("=");
  }
  return undefined;
}

async function loggedIn(req: IncomingMessage): Promise<boolean> {
  if (NO_LOGIN) return true;
  const value = cookieValue(req);
  if (!value) return false;
  const session = (await loadSessions())[sha256(value)];
  if (!session || session.expires < Date.now()) return false;
  return session.code === (await loginCodeId());
}

// Wrong codes: 5 from one address lock that address, 20 in all lock the form,
// both for 15 minutes. A failure older than that is forgotten.
const loginFailures = new Map<string, number[]>();

function lockedFor(ip: string): number {
  const now = Date.now();
  const mine = (loginFailures.get(ip) ?? []).filter((t) => now - t < LOCK_MS);
  const all = [...loginFailures.values()].flat().filter((t) => now - t < LOCK_MS);
  if (mine.length >= MAX_FAILURES) return Math.min(...mine) + LOCK_MS - now;
  if (all.length >= 4 * MAX_FAILURES) return Math.min(...all) + LOCK_MS - now;
  return 0;
}

async function login(req: IncomingMessage, res: ServerResponse): Promise<void> {
  if (!sameOrigin(req)) return sendJson(res, 403, { error: "Afvist" });
  const ip = req.socket.remoteAddress ?? "?";
  const wait = lockedFor(ip);
  if (wait > 0) {
    return sendJson(res, 429, { error: `For mange forkerte koder. Prøv igen om ${Math.ceil(wait / 60000)} min.` });
  }
  const codeId = await loginCodeId();
  if (!codeId) return sendJson(res, 403, { error: "Der er ikke sat en kode til siden endnu. Den sættes over SSH." });

  const body = await readBody(req, 1024);
  const code = typeof body.code === "string" ? body.code : "";
  if (!code || !(await checkCode(code, LOGIN_FILE))) {
    loginFailures.set(ip, [...(loginFailures.get(ip) ?? []), Date.now()]);
    console.warn(`⚠️ Wrong login code from ${ip}`);
    return sendJson(res, 403, { error: "Forkert kode" });
  }
  loginFailures.delete(ip);

  const id = randomBytes(32).toString("base64url");
  (await loadSessions())[sha256(id)] = { expires: Date.now() + SESSION_MS, code: codeId };
  await saveSessions();
  console.log(`🔓 Login from ${ip}`);
  res.writeHead(200, {
    "Content-Type": "application/json; charset=utf-8",
    "Set-Cookie": `${COOKIE}=${id}; Path=/; HttpOnly; SameSite=Strict; Max-Age=${SESSION_MS / 1000}`,
  });
  res.end(JSON.stringify({ ok: true }));
}

async function logout(req: IncomingMessage, res: ServerResponse): Promise<void> {
  const value = cookieValue(req);
  if (value) {
    delete (await loadSessions())[sha256(value)];
    await saveSessions();
  }
  res.writeHead(200, {
    "Content-Type": "application/json; charset=utf-8",
    "Set-Cookie": `${COOKIE}=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0`,
  });
  res.end(JSON.stringify({ ok: true }));
}

// ------------------------------------------------------------------- http ---

const CONTENT_TYPES: Record<string, string> = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".svg": "image/svg+xml",
};

function sendJson(res: ServerResponse, status: number, data: unknown): void {
  res.writeHead(status, { "Content-Type": "application/json; charset=utf-8" });
  res.end(JSON.stringify(data));
}

function errorText(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

async function readBody(req: IncomingMessage, limit = 1 << 20): Promise<Json> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > limit) throw new Error("For stor forespørgsel");
    chunks.push(chunk);
  }
  return chunks.length ? JSON.parse(Buffer.concat(chunks).toString("utf8")) : {};
}

async function serveStatic(res: ServerResponse, path: string): Promise<void> {
  const file = normalize(join(PUBLIC_DIR, path === "/" ? "index.html" : path));
  if (!file.startsWith(PUBLIC_DIR)) return sendJson(res, 404, { error: "Ikke fundet" });
  try {
    const data = await readFile(file);
    res.writeHead(200, {
      "Content-Type": CONTENT_TYPES[extname(file)] ?? "application/octet-stream",
      "Cache-Control": "no-cache",
    });
    res.end(data);
  } catch {
    sendJson(res, 404, { error: "Ikke fundet" });
  }
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url ?? "/", "http://localhost");
  try {
    if (req.method === "GET" && url.pathname === "/login") return await serveStatic(res, "/login.html");
    if (req.method === "POST" && url.pathname === "/api/login") return await login(req, res);
    if (req.method === "POST" && url.pathname === "/api/logout") return await logout(req, res);
    // Everything else needs a login. POSTs must also come from the page itself.
    if (!(await loggedIn(req))) {
      if (url.pathname.startsWith("/api/")) return sendJson(res, 401, { error: "Log ind først", login: true });
      res.writeHead(302, { Location: "/login" });
      return res.end();
    }
    if (req.method === "POST" && !sameOrigin(req)) return sendJson(res, 403, { error: "Afvist" });
    if (req.method === "GET" && url.pathname === "/api/admin/token") {
      return sendJson(res, 200, await tokenStatus());
    }
    if (req.method === "POST" && url.pathname === "/api/admin/token") {
      return await setToken(req, res);
    }
    if (req.method === "POST" && url.pathname === "/api/chat") {
      return await chat(res, await readBody(req));
    }
    if (req.method === "POST" && url.pathname === "/api/deploy") {
      return sendJson(res, 200, await deploy(await readBody(req)));
    }
    if (req.method === "POST" && url.pathname === "/api/sequences/delete") {
      return sendJson(res, 200, await deleteSequence(await readBody(req)));
    }
    if (req.method === "GET" && url.pathname === "/api/playlists") {
      return sendJson(res, 200, { playlists: await loadPlaylists() });
    }
    if (req.method === "POST" && url.pathname === "/api/playlists") {
      return sendJson(res, 200, await savePlaylist(await readBody(req)));
    }
    if (req.method === "POST" && url.pathname === "/api/playlists/delete") {
      return sendJson(res, 200, await deletePlaylist(await readBody(req)));
    }
    if (req.method === "POST" && url.pathname === "/api/playlists/play") {
      return sendJson(res, 200, await playPlaylist(await readBody(req)));
    }
    if (req.method === "POST" && url.pathname === "/api/power") {
      const body = await readBody(req);
      return sendJson(res, 200, await power(body.on === true));
    }
    if (req.method === "POST" && url.pathname === "/api/run") {
      const body = await readBody(req);
      const names = Array.isArray(body.names) ? body.names.map(String) : [];
      return sendJson(res, 200, await manager({ cmd: "runSequences", names }));
    }
    if (req.method === "GET" && url.pathname === "/api/status") {
      return sendJson(res, 200, await manager({ cmd: "getStatus" }));
    }
    if (req.method === "GET" && url.pathname === "/api/board") {
      return sendJson(res, 200, await boardStatus());
    }
    if (req.method === "GET" && url.pathname === "/api/sequences") {
      return sendJson(res, 200, await manager({ cmd: "getSequences" }));
    }
    if (req.method === "GET" && url.pathname === "/api/sequence") {
      const name = url.searchParams.get("name") ?? "";
      const seq = await manager({ cmd: "getSequenceCode", sequenceName: name });
      // Built-ins come back with their code too, but isCustom false.
      if (typeof seq.jsCode !== "string") {
        const error = (await isBuiltIn(name))
          ? `Kunne ikke læse koden til "${name}"`
          : `Sekvensen "${name}" findes ikke`;
        return sendJson(res, 200, { ...seq, error });
      }
      return sendJson(res, 200, { ...seq, error: undefined });
    }
    if (req.method === "GET") return await serveStatic(res, url.pathname);
    sendJson(res, 404, { error: "Ikke fundet" });
  } catch (err) {
    if (!res.headersSent) sendJson(res, 500, { error: errorText(err) });
    else res.end();
  }
});

if (process.argv.includes("--set-admin-code")) {
  await setCodeFromStdin(ADMIN_FILE, "admin code");
  process.exit(0);
}
if (process.argv.includes("--set-login-code")) {
  await setCodeFromStdin(LOGIN_FILE, "login code");
  process.exit(0);
}

server.listen(PORT, () => {
  console.log(`🎄 Julelys web på http://0.0.0.0:${PORT} (model ${MODEL}, socket ${SOCKET})`);
  if (NO_LOGIN) console.warn("⚠️ JULELYS_WEB_NO_LOGIN=1: the page is open to everyone on the network");
});
