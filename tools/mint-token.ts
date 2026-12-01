// Mints the owner session the Nora Glasses iPhone app uses for Nora's call relay (/api/v1/nora/relay needs an owner
// session token). Same scheme as server/auth.ts: the sessions table keeps sha256(token), the token itself
// goes to state/relay.token and never leaves this PC. Re-running replaces the app's old session.
//   bun C:\Users\VEDANT\nora-glasses\tools\mint-token.ts
import { Database } from "bun:sqlite";
import { createHash, randomBytes } from "node:crypto";
import { mkdirSync, writeFileSync } from "node:fs";

// The live server runs with DATA_DIR=C:/Users/VEDANT/agentic-os-ios/data (server/restart.ps1), not the checkout's data folder.
const AUTH_DB = process.env.NORA_AUTH_DB ?? "C:/Users/VEDANT/agentic-os-ios/data/auth.db";
const OUT = "C:/Users/VEDANT/nora-glasses/state/relay.token";
const AGENT = "nora-glasses (Ray-Ban Meta app)";
const YEARS = 5;

const db = new Database(AUTH_DB);
db.exec("PRAGMA busy_timeout = 5000");
const owner = db.query("SELECT id FROM users WHERE role = 'owner' ORDER BY id LIMIT 1").get() as { id: number } | null;
if (!owner) throw new Error("No owner user in auth.db");
db.query("DELETE FROM sessions WHERE user_agent = ?").run(AGENT);
const token = randomBytes(32).toString("base64url");
db.query("INSERT INTO sessions (token_hash, user_id, expires_at, created_at, user_agent) VALUES (?, ?, ?, ?, ?)")
  .run(createHash("sha256").update(token).digest("hex"), owner.id, Date.now() + YEARS * 365 * 864e5, new Date().toISOString(), AGENT);
mkdirSync("C:/Users/VEDANT/nora-glasses/state", { recursive: true });
writeFileSync(OUT, token);
console.log(`Session for owner ${owner.id} written to ${OUT} (expires in ${YEARS} years).`);
