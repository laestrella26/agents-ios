// Runs Craft Agents' own theme solver (packages/shared/src/config) over the Mac app's themes and prints the
// derived roles as JSON, so the iOS app uses exactly the Mac's colours. Usage: bun tools/themes.ts > out.json
import { readdirSync, readFileSync } from "fs";
import { homedir } from "os";
import { deriveThemeRoles } from "../../craft-agents-oss/packages/shared/src/config/theme-roles.ts";
import { resolveThemeRoleInput } from "../../craft-agents-oss/packages/shared/src/config/theme.ts";
const dir = `${homedir()}/.craft-agent/themes`;
const out: any[] = [];
for (const f of readdirSync(dir).filter(f => f.endsWith(".json")).sort()) {
  const t = JSON.parse(readFileSync(`${dir}/${f}`, "utf8"));
  const modes: string[] = t.supportedModes ?? ["light", "dark"];
  const entry: any = { id: f.replace(".json", ""), name: t.name ?? f, description: t.description ?? "", modes };
  for (const m of ["light", "dark"]) {
    if (!modes.includes(m)) continue;
    const input = resolveThemeRoleInput(t, m === "dark");
    entry[m] = deriveThemeRoles(input, m as any).vars;
  }
  out.push(entry);
}
console.log(JSON.stringify(out, null, 1));
