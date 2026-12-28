import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { after, describe, it } from "node:test";

const installFolder = path.resolve(import.meta.dirname, "../../install");
const updateScript = path.join(installFolder, "update-mac-node.sh");
const temporaryFolders: string[] = [];

after(() => temporaryFolders.forEach((folder) => fs.rmSync(folder, { recursive: true, force: true })));

function makeTemporaryFolder(): string {
  const folder = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "upd-")));
  temporaryFolders.push(folder);
  return folder;
}

function writeExecutable(file: string, text: string): void {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, `#!/bin/sh\n${text}`, { mode: 0o755 });
}

function git(folder: string, ...args: string[]): string {
  const identity = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"];
  return execFileSync("git", ["-C", folder, ...identity, ...args], { encoding: "utf8" }).trim();
}

/** Each stub notes what it was asked to do in $EVENTS and fails when $FAIL names it. $HOST is the machine ssh reached. */
const stubs = {
  ssh: `
socket=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) case "$2" in ControlPath=*) socket=\${2#ControlPath=} ;; esac; shift 2 ;;
    -O) exit 0 ;;
    -*) shift ;;
    *) break ;;
  esac
done
destination=$1
[ "$destination" != "\${UNREACHABLE:-}" ] || { echo "ssh: connect to host $destination: timed out" >&2; exit 255; }
[ $# -gt 1 ] || { echo "login $destination" >> "$EVENTS"; exit 0; }
case "$destination" in "$VM_DESTINATION") HOST=vm ;; "$MAC_DESTINATION") HOST=mac ;; *) exit 255 ;; esac
export HOST
cd "$WORLD/$HOST" && HOME="$WORLD/$HOST" SHELL="$WORLD/bin/login-shell" exec /bin/sh -c "$2"
`,
  "login-shell": `
[ -z "\${NOISE:-}" ] || echo "Welcome 0123456789012345678901234567890123456789"
if [ -n "\${CUT_HISTORY:-}" ]; then /bin/sh -c "$2" | sed "/^history: complete/d"; else /bin/sh -c "$2"; fi
status=$?
[ -z "\${NOISE:-}" ] || echo "bye"
exit $status
`,
  id: `
case "$1" in
  -un) echo owner ;;
  -u) echo 1000 ;;
  -Gn) if [ "$HOST" = mac ]; then echo "staff admin"; else echo "users sudo"; fi ;;
esac
`,
  make: `
echo "$HOST make dist" >> "$EVENTS"
[ "\${FAIL:-}" != "$HOST-make" ] || exit 2
mkdir -p dist && git rev-parse HEAD > dist/VERSION
`,
  sudo: `
if [ "$1" = -p ]; then echo "$HOST: $2" >> "$WORLD/prompts"; shift 2; elif [ "$1" != -n ]; then echo "$HOST: no prompt" >> "$WORLD/prompts"; fi
if [ "$1 $2" = "sh -c" ]; then shift; exec /bin/sh "$@"; fi
if [ "$1" = -n ]; then
  # mac-test must be started in a session of its own, without stdin and without the descriptors of the terminal.
  [ "$2 $3 $4 $5" = "-u paseo -H /usr/local/bin/mac-test" ] || { echo "unexpected sudo $*" >> "$EVENTS"; exit 1; }
  [ "$(ps -o sid= -p $$ | tr -d ' ')" = $$ ] || echo "mac-test shares the session of the terminal" >> "$EVENTS"
  [ "$(readlink /proc/$$/fd/0)" = /dev/null ] || echo "mac-test has a stdin" >> "$EVENTS"
  for descriptor in 3 4; do [ ! -e /proc/$$/fd/$descriptor ] || echo "mac-test has descriptor $descriptor" >> "$EVENTS"; done
  shift 5
  echo "agent $*" >> "$EVENTS"
  [ -z "\${NOISE:-}" ] || printf 'bell\\007 and escape\\033[2J\\n'
  case "$*" in
    doctor) [ "\${FAIL:-}" != doctor ] || { [ ! -e "$WORLD/installed" ] || { echo "FAIL thing: broken"; exit 1; }; } ;;
    drain)
      touch "$WORLD/draining"
      [ "\${FAIL:-}" != drain-lost ] || exit 255
      [ "\${FAIL:-}" != drain-interrupted ] || exit 130 ;;
    "drain --resume") rm -f "$WORLD/draining" ;;
  esac
  exit 0
fi
shift
echo "$HOST sudo $*" >> "$EVENTS"
[ "\${FAIL:-}" != "$HOST-install" ] || exit 1
[ "\${FAIL:-}" != rollback-interrupted ] || [ "$HOST \${2:-}" != "mac rollback" ] || exit 1
touch "$WORLD/installed"
if [ "$HOST" = vm ]; then root="$WORLD/vm-installed/lib" version=vm/VERSION; else root="$WORLD/mac-installed/libexec" version=VERSION; fi
if [ "\${2:-}" = rollback ]; then
  mv "$root/mac-node" "$root/.mac-node-swap" && mv "$root/.mac-node-previous" "$root/mac-node" && mv "$root/.mac-node-swap" "$root/.mac-node-previous"
else
  rm -rf "$root/.mac-node-previous" && cp -R "$root/mac-node" "$root/.mac-node-previous" && cp dist/VERSION "$root/mac-node/$version"
fi
`,
};

interface World {
  folder: string;
  oldCommit: string;
  newCommit: string;
  configFile: string;
  run: (args?: string[], options?: { answer?: string; env?: Record<string, string>; script?: string }) => ReturnType<typeof runScript>;
  events: () => string[];
  sudoPrompts: () => string[];
  setInstalled: (commit: string) => void;
  installed: (machine: "vm" | "mac") => string;
  removeVersionFiles: () => void;
  record: () => string;
  head: (machine: "vm" | "mac") => string;
}

function runScript(script: string, args: string[], input: string, env: Record<string, string>) {
  const result = spawnSync("sh", [script, ...args], { input, env, encoding: "utf8", timeout: 60_000 });
  return { exitCode: result.status, output: result.stdout + result.stderr };
}

/** A shared origin with an old and a new commit, a clone on each "machine" at the old one, and stubs on PATH. */
function createWorld({ changedPath = "Sources/a.swift", vmClone = "mac-node", macClone = "mac-node", destinations = ["owner@vm.test", "admin@mac.test"], config, subject = "new feature" }:
  { subject?: string; changedPath?: string; vmClone?: string; macClone?: string; destinations?: string[]; config?: string } = {}): World {
  const folder = makeTemporaryFolder();
  const [vmDestination = "", macDestination = ""] = destinations;
  Object.entries(stubs).forEach(([name, text]) => writeExecutable(path.join(folder, "bin", name), text));

  const origin = path.join(folder, "origin");
  fs.mkdirSync(path.join(origin, "install"), { recursive: true });
  git(origin, "init", "--quiet", "--initial-branch=main");
  fs.copyFileSync(updateScript, path.join(origin, "install", "update-mac-node.sh"));
  fs.writeFileSync(path.join(origin, ".gitignore"), "dist/\n");
  git(origin, "add", "-A");
  git(origin, "commit", "--quiet", "-m", "installed commit");
  const oldCommit = git(origin, "rev-parse", "HEAD");
  const clones = { vm: path.join(folder, "vm", vmClone), mac: path.join(folder, "mac", macClone) };
  Object.values(clones).forEach((clone) => execFileSync("git", ["clone", "--quiet", origin, clone]));
  fs.mkdirSync(path.dirname(path.join(origin, changedPath)), { recursive: true });
  fs.writeFileSync(path.join(origin, changedPath), "new\n");
  git(origin, "add", "-A");
  git(origin, "commit", "--quiet", "-m", subject);

  const installDirs = { vm: path.join(folder, "vm-installed/lib/mac-node"), mac: path.join(folder, "mac-installed/libexec/mac-node") };
  const versionFiles = { vm: path.join(installDirs.vm, "vm/VERSION"), mac: path.join(installDirs.mac, "VERSION") };
  Object.values(versionFiles).forEach((file) => {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, `${oldCommit}\n`);
  });

  const configFile = path.join(folder, "owner/.config/mac-node/update.conf");
  fs.mkdirSync(path.dirname(configFile), { recursive: true });
  fs.writeFileSync(configFile, config ?? `# test\nvm_ssh = ${vmDestination}\nmac_ssh=${macDestination} # the Mac\nvm_clone = ~/${vmClone}\nmac_clone = ~/${macClone}\n`, { mode: 0o600 });

  const eventsFile = path.join(folder, "events");
  const env = {
    PATH: `${path.join(folder, "bin")}:${process.env["PATH"]}`,
    HOME: path.join(folder, "owner"),
    TMPDIR: os.tmpdir(),
    WORLD: folder,
    EVENTS: eventsFile,
    VM_DESTINATION: vmDestination,
    MAC_DESTINATION: macDestination,
    MAC_NODE_VM_INSTALL_DIR: installDirs.vm,
    MAC_NODE_MAC_INSTALL_DIR: installDirs.mac,
    GIT_CONFIG_NOSYSTEM: "1",
  };
  return {
    folder,
    oldCommit,
    newCommit: git(origin, "rev-parse", "HEAD"),
    configFile,
    run: (args = [], { answer = "y", env: extra = {}, script = updateScript } = {}) => runScript(script, args, `${answer}\n`, { ...env, ...extra }),
    events: () => (fs.existsSync(eventsFile) ? fs.readFileSync(eventsFile, "utf8").trim().split("\n") : []),
    sudoPrompts: () => fs.readFileSync(path.join(folder, "prompts"), "utf8").trim().split("\n"),
    setInstalled: (commit) => Object.values(versionFiles).forEach((file) => fs.writeFileSync(file, `${commit}\n`)),
    installed: (machine) => (fs.existsSync(versionFiles[machine]) ? fs.readFileSync(versionFiles[machine], "utf8").trim() : ""),
    removeVersionFiles: () => Object.values(versionFiles).forEach((file) => fs.rmSync(file)),
    head: (machine) => git(clones[machine], "rev-parse", "HEAD"),
    record: () => git(clones.vm, "config", "--default", "", "--get", "macnode.unfinishedRun"),
  };
}

/** Commits a change of `changedPath` in the shared origin of `world`. */
function addCommit(world: World, subject: string, changedPath: string): void {
  const origin = path.join(world.folder, "origin");
  fs.mkdirSync(path.dirname(path.join(origin, changedPath)), { recursive: true });
  fs.appendFileSync(path.join(origin, changedPath), `${subject}\n`);
  git(origin, "add", "-A");
  git(origin, "commit", "--quiet", "-m", subject);
}

/** Merges a branch with one commit into main, with the message that GitHub writes. */
function addMergedPullRequest(world: World, number: number, title: string, changedPath: string): void {
  const origin = path.join(world.folder, "origin");
  git(origin, "switch", "--quiet", "-c", `branch-${number}`);
  addCommit(world, `work of branch ${number}`, changedPath);
  git(origin, "switch", "--quiet", "main");
  git(origin, "merge", "--quiet", "--no-ff", "-m", `Merge pull request #${number} from someone/branch-${number}`, "-m", title, `branch-${number}`);
}

/** The lines listed under each machine by --check, without their hashes. */
function listedLines(world: World): { mac: string[]; vm: string[] } {
  const { exitCode, output } = world.run(["--check"]);
  assert.equal(exitCode, 0, output);
  const linesOf = (machine: string) => {
    const section = output.split(new RegExp(`^update: ${machine}: installed .*\n`, "m"))[1] ?? "";
    return section.split(/^update: /m)[0]!.trimEnd().split("\n").map((line) => line.replace(/^[0-9a-f]{7,} /, ""));
  };
  return { mac: linesOf("Mac"), vm: linesOf("VM") };
}

const logins = ["login owner@vm.test", "login admin@mac.test"];
const normalRun = [
  ...logins,
  "mac make dist",
  "vm make dist",
  "agent drain",
  "mac sudo install/mac.sh",
  "vm sudo install/vm.sh",
  "agent doctor",
  "agent drain --resume",
];

describe("update-mac-node.sh", () => {
  it("builds both, drains, installs the Mac then the VM, checks and resumes", () => {
    const world = createWorld();
    const { exitCode, output } = world.run();
    assert.equal(exitCode, 0, output);
    assert.deepEqual(world.events(), normalRun);
    assert.equal(world.installed("mac"), world.newCommit);
    assert.equal(world.installed("vm"), world.newCommit);
    assert.match(output, /new feature/);
    assert.doesNotMatch(output, /this copy differs/);
    assert.equal(world.record(), "");
  });

  it("names the machine and the account in every password prompt", () => {
    const world = createWorld();
    const { output } = world.run();
    world.run(["--rollback"]);
    const vm = "vm: VM password for %p";
    const mac = "mac: Mac: sudo password for %p: ";
    assert.deepEqual(world.sudoPrompts(), [vm, mac, vm, vm, vm, vm, vm, mac, vm, vm]);
    const hint = "a password asked now is that account's login password, or your SSH key's passphrase";
    assert.ok(output.includes(`connecting to the VM (owner@vm.test); ${hint}`), output);
    assert.ok(output.includes(`connecting to the Mac (admin@mac.test); ${hint}`), output);
  });

  it("reads values past what a login shell prints, and strips control characters of mac-test", () => {
    const world = createWorld();
    const { exitCode, output } = world.run([], { env: { NOISE: "1" } });
    assert.equal(exitCode, 0, output);
    assert.deepEqual(world.events(), normalRun);
    assert.ok(output.includes("bell? and escape?[2J"), output);
    assert.doesNotMatch(output, /[\x00-\x08\x1b]/);
  });

  it("strips control characters from commit subjects", () => {
    const world = createWorld({ subject: "evil\u001b]0;title\u0007 feature" });
    const { output } = world.run(["--check"]);
    assert.ok(output.includes("evil?]0;title? feature"), output);
    assert.doesNotMatch(output, /[\x07\x1b]/);
  });

  it("lists a merged pull request once, by number and title, and a direct commit by its subject", () => {
    const world = createWorld({ changedPath: "install/common.sh", subject: "direct push" });
    addMergedPullRequest(world, 7, "Faster builds", "install/common.sh");
    const expected = ["#7 Faster builds", "direct push"];
    assert.deepEqual(listedLines(world), { mac: expected, vm: expected });
  });

  it("leaves out of a machine's list what does not change it, and counts it", () => {
    const world = createWorld({ changedPath: "Sources/a.swift", subject: "Mac fix" });
    addMergedPullRequest(world, 8, "VM only", "vm/src/a.ts");
    assert.deepEqual(listedLines(world), {
      mac: ["Mac fix", "(1 more does not change this machine)"],
      vm: ["#8 VM only", "(1 more does not change this machine)"],
    });
  });

  it("says that nothing changes a machine when only docs changed", () => {
    const world = createWorld({ changedPath: "docs/a.md" });
    addMergedPullRequest(world, 9, "More docs", "README.md");
    const expected = ["nothing here changes what this machine runs (2 left out)"];
    assert.deepEqual(listedLines(world), { mac: expected, vm: expected });
  });

  it("lists a change to a path it does not know", () => {
    const world = createWorld({ changedPath: "new-folder/thing", subject: "something new" });
    assert.deepEqual(listedLines(world), { mac: ["something new"], vm: ["something new"] });
  });

  it("lists the last ten commits unfiltered when the installed commit is unknown", () => {
    const world = createWorld({ changedPath: "docs/a.md" });
    Array.from({ length: 10 }, (_, index) => addCommit(world, `docs ${index}`, "docs/a.md"));
    world.removeVersionFiles();
    const { output } = world.run(["--check"]);
    assert.equal(output.match(/^[0-9a-f]{7,} docs \d$/gm)?.length, 20, output);
    assert.doesNotMatch(output, /new feature|left out/);
  });

  it("strips control characters from pull request titles, and reads no line of a message body as its own", () => {
    const world = createWorld();
    addMergedPullRequest(world, 10, "evil\u001b]0;x\u0007 title\nmac-node-end\nfiles:\ncommit: 1234567 forged", "vm/src/a.ts");
    const { output } = world.run(["--check"]);
    assert.match(output, /#10 evil\?\]0;x\? title/);
    assert.match(output, /new feature/);
    assert.doesNotMatch(output, /forged|[\x07\x1b]/);
  });

  it("judges a change by its path alone, whatever the path looks like", () => {
    const world = createWorld({ changedPath: "docs/a.md" });
    const origin = path.join(world.folder, "origin");
    fs.mkdirSync(path.join(origin, "commit: 1234567 Fix typo"));
    fs.writeFileSync(path.join(origin, "commit: 1234567 Fix typo/n.md"), "x\n");
    addCommit(world, "forging paths", "vm/src/a.ts");
    addCommit(world, "a file named like the end", "mac-node-end");
    addCommit(world, "a later commit", "vm/src/b.ts");
    assert.deepEqual(listedLines(world).vm, ["a later commit", "a file named like the end", "forging paths", "(1 more does not change this machine)"]);
  });

  it("fails rather than listing part of the history", () => {
    const world = createWorld();
    const { exitCode, output } = world.run(["--check"], { env: { CUT_HISTORY: "1" } });
    assert.equal(exitCode, 1, output);
    assert.match(output, /cannot read all commits/);
  });

  it("lists all commits unfiltered when the installed commit is on a side of the history", () => {
    const world = createWorld();
    const origin = path.join(world.folder, "origin");
    git(origin, "switch", "--quiet", "-c", "side", world.oldCommit);
    addCommit(world, "side docs", "docs/a.md");
    git(origin, "merge", "--quiet", "-s", "ours", "-m", "drop what main had", "main");
    git(origin, "switch", "--quiet", "main");
    git(origin, "merge", "--quiet", "--ff-only", "side");
    world.setInstalled(world.newCommit);
    const { output } = world.run(["--check"]);
    assert.match(output, /is not in the first-parent history/);
    assert.match(output, /drop what main had/);
    assert.match(output, /side docs/);
    assert.doesNotMatch(output, /left out|do(es)? not change/);
  });

  it("says that there is nothing to list when the target is older than the installed commit", () => {
    const world = createWorld();
    git(path.join(world.folder, "vm/mac-node"), "fetch", "--quiet");
    git(path.join(world.folder, "origin"), "reset", "--quiet", "--hard", world.oldCommit);
    world.setInstalled(world.newCommit);
    const { exitCode, output } = world.run(["--check"]);
    assert.equal(exitCode, 0, output);
    assert.match(output, /does not come after the installed commit/);
    assert.doesNotMatch(output, /unbound/);
  });

  it("lists a Markdown file of the VM's sources, which is installed there", () => {
    const world = createWorld({ changedPath: "vm/src/n.md", subject: "notes" });
    assert.deepEqual(listedLines(world).vm, ["notes"]);
  });

  it("shows a commit with one parent by its own subject, although it reads like a merge", () => {
    const world = createWorld({ subject: "Merge pull request #12 from someone/branch\n\nFix typo" });
    assert.deepEqual(listedLines(world).mac, ["Merge pull request #12 from someone/branch"]);
  });

  it("starts mac-test without a terminal, and Ctrl-C ends it", () => {
    const script = fs.readFileSync(updateScript, "utf8");
    assert.match(script, /sudo -p "\$vm_sudo_prompt" sh -c "setsid --wait/);
    assert.match(script, /sudo -n -u "\$agent" -H "\$mac_test" "\$@" < \/dev\/null 2>&1 3>&- 4>&-/);
    assert.equal(script.match(/\$mac_test|mac-test (drain|doctor)/g)?.filter((use) => use === "$mac_test").length, 2);
    assert.match(fs.readFileSync(path.join(installFolder, "vm.sh"), "utf8"), /setsid --wait \/usr\/bin\/sudo -n -u "\$agent_user" -H "\$@" 2>&1 3>&- 4>&-/);

    const folder = makeTemporaryFolder();
    writeExecutable(path.join(folder, "sudo"), `if [ "$1" = -p ]; then shift 2; fi\nif [ "$1" = sh ]; then shift; exec /bin/sh "$@"; fi\nsleep 30 & echo $! > '${folder}/pid'; wait\n`);
    const definition = script.slice(script.indexOf("\nas_agent() {"), script.indexOf("\nAS_AGENT\n"));
    // Ctrl-C reaches the process group of the terminal, which the session of mac-test is not part of.
    const interrupt = `${definition}\n(sleep 1; kill -s INT 0) &\nas_agent drain`;
    const { status } = spawnSync("setsid", ["--wait", "/bin/sh", "-c", interrupt], { env: { PATH: `${folder}:${process.env["PATH"]}` }, timeout: 20_000 });
    assert.notEqual(status, 0);
    const macTestPid = fs.readFileSync(path.join(folder, "pid"), "utf8").trim();
    assert.equal(spawnSync("kill", ["-0", macTestPid]).status, 1, "mac-test was left running");
  });

  it("changes nothing when the answer is no", () => {
    const world = createWorld();
    const { exitCode } = world.run([], { answer: "n" });
    assert.equal(exitCode, 0);
    assert.deepEqual(world.events(), logins);
    assert.equal(world.head("vm"), world.oldCommit);
  });

  it("only shows with --check, naming the configuration and connections", () => {
    const world = createWorld();
    const { exitCode, output } = world.run(["--check"]);
    assert.equal(exitCode, 0, output);
    assert.ok(output.includes(`configuration ${world.configFile}: VM owner@vm.test, Mac admin@mac.test`), output);
    assert.deepEqual(world.events(), logins);
    assert.equal(world.head("vm"), world.oldCommit);
    assert.equal(world.head("mac"), world.oldCommit);
  });

  it("neither builds, drains nor installs the Mac for a VM-only change", () => {
    const world = createWorld({ changedPath: "vm/src/a.ts" });
    const { exitCode, output } = world.run();
    assert.equal(exitCode, 0, output);
    assert.deepEqual(world.events(), [...logins, "vm make dist", "vm sudo install/vm.sh", "agent doctor"]);
  });

  it("does not drain when a build fails", () => {
    const world = createWorld();
    const { exitCode, output } = world.run([], { env: { FAIL: "vm-make" } });
    assert.notEqual(exitCode, 0);
    assert.deepEqual(world.events(), [...logins, "mac make dist", "vm make dist"]);
    assert.match(output, /nothing was installed or drained/);
  });

  it("stays drained when the Mac install fails", () => {
    const world = createWorld();
    const { exitCode, output } = world.run([], { env: { FAIL: "mac-install" } });
    assert.notEqual(exitCode, 0);
    assert.equal(world.events().at(-1), "mac sudo install/mac.sh");
    assert.match(output, /was not resumed/);
    assert.match(output, /--rollback/);
  });

  it("stays drained when doctor fails, and a second run finishes the job", () => {
    const world = createWorld();
    const failed = world.run([], { env: { FAIL: "doctor" } });
    assert.notEqual(failed.exitCode, 0);
    assert.ok(!world.events().includes("agent drain --resume"), failed.output);
    assert.equal(world.record(), `update ${world.newCommit} mac vm`);

    const failedAgain = world.run([], { env: { FAIL: "doctor" } });
    assert.match(failedAgain.output, /was not resumed/);

    const earlierEvents = world.events().length;
    const rerun = world.run();
    assert.equal(rerun.exitCode, 0, rerun.output);
    assert.deepEqual(world.events().slice(earlierEvents), normalRun);
    assert.equal(world.record(), "");
  });

  it("reinstalls both after a failed VM install, although the Mac shows the new version", () => {
    const world = createWorld();
    const failed = world.run([], { env: { FAIL: "vm-install" } });
    assert.notEqual(failed.exitCode, 0);
    assert.match(failed.output, /was not resumed.*\n.*then run: sh /);
    assert.equal(world.installed("mac"), world.newCommit);

    const earlierEvents = world.events().length;
    const rerun = world.run();
    assert.equal(rerun.exitCode, 0, rerun.output);
    assert.deepEqual(world.events().slice(earlierEvents), normalRun);
  });

  it("reruns a failed VM-only update without draining", () => {
    const world = createWorld({ changedPath: "vm/src/a.ts" });
    assert.notEqual(world.run([], { env: { FAIL: "doctor" } }).exitCode, 0);
    const earlierEvents = world.events().length;
    const { exitCode, output } = world.run();
    assert.equal(exitCode, 0, output);
    assert.deepEqual(world.events().slice(earlierEvents), [...logins, "vm make dist", "vm sudo install/vm.sh", "agent doctor"]);
    assert.equal(world.record(), "");
  });

  it("finishes an interrupted rollback without swapping the VM back", () => {
    const world = createWorld();
    world.run();
    assert.notEqual(world.run(["--rollback"], { env: { FAIL: "rollback-interrupted" } }).exitCode, 0);
    assert.equal(world.installed("vm"), world.oldCommit);
    assert.equal(world.installed("mac"), world.newCommit);
    const earlierEvents = world.events().length;
    const { exitCode, output } = world.run(["--rollback"]);
    assert.equal(exitCode, 0, output);
    assert.deepEqual(world.events().slice(earlierEvents), [
      ...logins, "agent drain", "mac sudo install/mac.sh rollback", "agent doctor", "agent drain --resume",
    ]);
    assert.equal(world.installed("vm"), world.oldCommit);
    assert.equal(world.installed("mac"), world.oldCommit);
  });

  it("keeps an earlier install without VERSION when a failed rollback is run again", () => {
    const world = createWorld();
    world.removeVersionFiles();
    world.run();
    assert.notEqual(world.run(["--rollback"], { env: { FAIL: "doctor" } }).exitCode, 0);
    const earlierEvents = world.events().length;
    const { exitCode, output } = world.run(["--rollback"]);
    assert.equal(exitCode, 0, output);
    assert.deepEqual(world.events().slice(earlierEvents), [...logins, "agent doctor", "agent drain --resume"]);
    assert.equal(world.installed("vm"), "");
    assert.equal(world.installed("mac"), "");
  });

  it("does not claim the Mac resumed when the connection is lost while draining", () => {
    const world = createWorld();
    const { exitCode, output } = world.run([], { env: { FAIL: "drain-lost" } });
    assert.equal(exitCode, 255);
    assert.equal(world.events().at(-1), "agent drain");
    assert.match(output, /may still be draining/);
    assert.match(output, /run: sh .*update-mac-node\.sh \(it resumes the Mac\)/);
  });

  it("resumes when the drain is interrupted before anything is installed", () => {
    const world = createWorld();
    const { exitCode, output } = world.run([], { env: { FAIL: "drain-interrupted" } });
    assert.equal(exitCode, 130);
    assert.equal(world.events().at(-1), "agent drain --resume");
    assert.match(output, /nothing was installed and the Mac accepts jobs again/);
    assert.equal(world.record(), "");
  });

  it("resumes a Mac that the owner had drained by hand", () => {
    const world = createWorld();
    fs.writeFileSync(path.join(world.folder, "draining"), "");
    const { exitCode, output } = world.run();
    assert.equal(exitCode, 0, output);
    assert.ok(!fs.existsSync(path.join(world.folder, "draining")));
  });

  it("rolls both back once, the VM first", () => {
    const world = createWorld();
    world.run();
    const { exitCode, output } = world.run(["--rollback"]);
    assert.equal(exitCode, 0, output);
    assert.equal(world.installed("mac"), world.oldCommit);
    assert.equal(world.installed("vm"), world.oldCommit);
    assert.deepEqual(world.events().slice(-5), [
      "agent drain",
      "vm sudo install/vm.sh rollback",
      "mac sudo install/mac.sh rollback",
      "agent doctor",
      "agent drain --resume",
    ]);
    assert.match(world.run(["--rollback"]).output, /nothing to do/);
  });

  it("rolls back only the VM when the last update skipped the Mac", () => {
    const world = createWorld({ changedPath: "vm/src/a.ts" });
    world.run();
    const { exitCode, output } = world.run(["--rollback"]);
    assert.equal(exitCode, 0, output);
    assert.deepEqual(world.events().slice(-2), ["vm sudo install/vm.sh rollback", "agent doctor"]);
  });

  it("stops when the two machines resolve different commits", () => {
    const world = createWorld();
    const otherOrigin = path.join(world.folder, "other-origin");
    execFileSync("git", ["clone", "--quiet", path.join(world.folder, "origin"), otherOrigin]);
    git(otherOrigin, "commit", "--quiet", "--allow-empty", "-m", "only here");
    git(path.join(world.folder, "mac/mac-node"), "remote", "set-url", "origin", otherOrigin);
    const { exitCode, output } = world.run();
    assert.equal(exitCode, 1);
    assert.match(output, /origin\/main differs/);
    assert.deepEqual(world.events(), logins);
  });

  it("stops before any change when one machine is unreachable", () => {
    const world = createWorld();
    const { exitCode, output } = world.run([], { env: { UNREACHABLE: "admin@mac.test" } });
    assert.equal(exitCode, 1);
    assert.match(output, /cannot log in to admin@mac.test; nothing was changed/);
    assert.deepEqual(world.events(), ["login owner@vm.test"]);
    assert.equal(world.head("vm"), world.oldCommit);
  });

  it("reaches the hosts and clone folders of the configuration", () => {
    const world = createWorld({ destinations: ["me@new-vm", "boss@new-mac"], vmClone: "src/node", macClone: "work/node" });
    const { exitCode, output } = world.run();
    assert.equal(exitCode, 0, output);
    assert.deepEqual(world.events().slice(0, 2), ["login me@new-vm", "login boss@new-mac"]);
    assert.equal(world.head("mac"), world.newCommit);
  });

  it("says how to refresh a copy that differs from the confirmed commit", () => {
    const world = createWorld();
    const copy = path.join(world.folder, "owner/update-mac-node.sh");
    fs.writeFileSync(copy, `${fs.readFileSync(updateScript, "utf8")}\n# older\n`);
    const { output } = world.run(["--check"], { script: copy });
    assert.match(output, /this copy differs/);
  });

  it("prints how to create a missing configuration", () => {
    const world = createWorld();
    fs.rmSync(world.configFile);
    const { exitCode, output } = world.run();
    assert.equal(exitCode, 1);
    assert.match(output, /update\.conf\.example/);
    assert.deepEqual(world.events(), []);
  });

  const refusedConfigs: [string, string, RegExp][] = [
    ["an unknown key", "vm_ssh = a@b\nmac_ssh = c@d\nport = 22\n", /unknown key 'port'/],
    ["a duplicate key", "vm_ssh = a@b\nvm_ssh = a@b\n", /set twice/],
    ["a missing key", "vm_ssh = a@b\n", /mac_ssh is not set/],
    ["an unsafe value", "vm_ssh = a@b;reboot\n", /not allowed/],
    ["a command in a path", "vm_clone = $(reboot)\n", /not allowed/],
    ["a leading dash", "vm_ssh = -oProxyCommand=x\n", /must not start with -/],
  ];
  for (const [what, config, message] of refusedConfigs) {
    it(`refuses a configuration with ${what}`, () => {
      const world = createWorld({ config });
      const { exitCode, output } = world.run();
      assert.equal(exitCode, 1);
      assert.match(output, message);
      assert.deepEqual(world.events(), []);
    });
  }

  it("refuses a configuration that others can write", () => {
    const world = createWorld();
    fs.chmodSync(world.configFile, 0o620);
    const { exitCode, output } = world.run();
    assert.equal(exitCode, 1);
    assert.match(output, /writable by group or others/);
  });
});

describe("the installers' kept install (common.sh)", () => {
  const folder = makeTemporaryFolder();
  const installDir = path.join(folder, "mac-node");
  const call = (command: string) =>
    spawnSync("sh", ["-c", `set -eu; fail() { echo "$*" >&2; exit 1; }; install_dir='${installDir}'; version_path=VERSION; . '${installFolder}/common.sh'; ${command}`], { encoding: "utf8" });
  const stage = (version: string) => {
    fs.mkdirSync(path.join(folder, "stage"));
    fs.writeFileSync(path.join(folder, "stage/VERSION"), version);
    assert.equal(call(`replace_install_dir '${folder}/stage'`).status, 0);
  };
  const versionIn = (name: string) => fs.readFileSync(path.join(folder, name, "VERSION"), "utf8");

  it("keeps the earlier version when the same one is installed again, and finishes an interrupted swap once", () => {
    fs.rmSync(installDir, { recursive: true, force: true });
    stage("1");
    stage("2");
    stage("2");
    assert.deepEqual([versionIn("mac-node"), versionIn(".mac-node-previous")], ["2", "1"]);

    // Interrupted after the kept install was put in place.
    fs.renameSync(installDir, path.join(folder, ".mac-node-swap"));
    fs.renameSync(path.join(folder, ".mac-node-previous"), installDir);
    assert.equal(call("swap_with_previous_install").status, 0);
    assert.deepEqual([versionIn("mac-node"), versionIn(".mac-node-previous")], ["1", "2"]);
    fs.rmSync(installDir, { recursive: true });
    fs.rmSync(path.join(folder, ".mac-node-previous"), { recursive: true });
  });

  it("keeps one replaced install, swaps it back and repairs an interrupted run", () => {
    assert.notEqual(call("swap_with_previous_install").status, 0);
    stage("1");
    stage("2");
    stage("3");
    assert.deepEqual([versionIn("mac-node"), versionIn(".mac-node-previous")], ["3", "2"]);

    assert.equal(call("swap_with_previous_install").status, 0);
    assert.deepEqual([versionIn("mac-node"), versionIn(".mac-node-previous")], ["2", "3"]);

    fs.renameSync(installDir, path.join(folder, ".mac-node-swap"));
    assert.equal(call("recover_install_dir").status, 0);
    assert.equal(versionIn("mac-node"), "2");

    fs.renameSync(installDir, path.join(folder, ".mac-node-previous.tmp"));
    fs.rmSync(path.join(folder, ".mac-node-previous"), { recursive: true });
    fs.renameSync(path.join(folder, ".mac-node-previous.tmp"), path.join(folder, ".mac-node-previous"));
    stage("4");
    assert.deepEqual([versionIn("mac-node"), versionIn(".mac-node-previous")], ["4", "2"]);
  });
});
