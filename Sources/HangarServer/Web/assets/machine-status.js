// What the Machines page and the Deploy sheet say about a Mac: paused or not, whether it is the Mac the server
// runs on, and its VM builds. No imports, so the tests run it in JXA.

/** A machine is online when it was seen within the last 90 seconds (`Machine.isOnline` on the server). */
function isOnline(machine, now = new Date()) {
  if (!machine?.lastSeenAt) return false;
  const seen = new Date(machine.lastSeenAt);
  return !Number.isNaN(seen.getTime()) && now - seen <= 90_000;
}

/** Whether `machine` is the Mac Hangar's server runs on: named like its LocalHostName, ignoring case (as `/setup`). */
function isServerMac(machine, hostName) {
  if (!hostName || !machine?.name) return false;
  return machine.name.toLowerCase() === String(hostName).toLowerCase();
}

/**
 * The load headline and the line under it, `{ headline, detail }`. `headline` is null while jobs run: the page names
 * them ("Building Legilo 88 · macOS"). `vmNotReady`: a VM Mac with no slot ready, which takes no builds; "Idle"
 * would read as available.
 */
function loadText({ running, max, paused, vmNotReady = false }) {
  const count = `${running} of ${max} ${max === 1 ? 'job' : 'jobs'} running`;
  if (!paused) {
    if (running === 0 && vmNotReady) return { headline: 'Not Taking Builds', detail: 'VM builds aren’t ready yet' };
    return { headline: running === 0 ? 'Idle' : null, detail: count };
  }
  if (running === 0) {
    return { headline: 'Builds Paused', detail: vmNotReady ? 'VM builds aren’t ready yet' : 'No new builds until resumed' };
  }
  return { headline: null, detail: `${count} · no new builds after this` };
}

/** The button that turns builds off and on again. */
function pauseButtonLabel(paused) {
  return paused ? 'Resume Builds' : 'Pause Builds';
}

/** The toast once the server said yes. `machine` is the updated machine. */
function pauseToast(machine) {
  if (!machine.paused) return `${machine.name} takes builds again`;
  const running = Array.isArray(machine.report?.runningJobIDs) ? machine.report.runningJobIDs.length : 0;
  if (running === 0) return `Builds paused on ${machine.name}`;
  return `Builds paused on ${machine.name}. ${running === 1 ? 'The build it is running finishes' : 'The builds it is running finish'} first.`;
}

/**
 * A Mac in the Deploy sheet's "where" list (a `DeployCheckMachine`): `{ detail, dot }`. A paused Mac's own reason
 * ("builds paused") is said once, up front.
 */
function deployMachineLine(machine) {
  if (!machine.online) return { detail: machine.paused ? 'Offline · builds paused' : 'Offline', dot: 'offline' };
  const waits = (machine.waits ?? []).filter((reason) => reason !== 'builds paused');
  const problems = machine.problems ?? [];
  const head = machine.paused ? 'Builds paused' : 'Online';
  if (problems.length) return { detail: `${head} · ${joinList(problems)}`, dot: 'warning' };
  if (machine.paused) {
    return { detail: `Builds paused · waits until you resume it${waits.length ? `; ${joinList(waits)}` : ''}`, dot: 'paused' };
  }
  return { detail: waits.length ? `Online · ${joinList(waits)}` : 'Online · can build it', dot: 'online' };
}

/**
 * A VM Mac's line on the Machines page (`report.vm`, a `VMReport`): `{ text, problem }`, e.g. "VM builds · 1 slot
 * (1 free) · Xcode 27.2 · network filter on". Short enough for a phone; `problem` is set only while no slot is ready.
 */
function vmLine(vm) {
  const slots = vm.slots ?? 0;
  const configured = Math.max(vm.configuredSlots ?? slots, slots);
  const noun = (count) => (count === 1 ? 'slot' : 'slots');
  let capacity;
  if (slots === 0) capacity = 'not ready';
  else if (configured > slots) capacity = `${slots} of ${configured} ${noun(configured)} (${vm.freeSlots ?? 0} free)`;
  else capacity = `${slots} ${noun(slots)} (${vm.freeSlots ?? 0} free)`;
  const versions = [...new Set((vm.images ?? []).map((image) => image.xcode).filter(Boolean))]
    .sort((a, b) => b.localeCompare(a, 'en', { numeric: true }));
  const xcode = versions.length ? `Xcode ${versions.join(', ')}` : 'no Xcode image';
  const filter = vm.networkFilter ? 'network filter on' : 'network filter off';
  return {
    text: `VM builds · ${capacity} · ${xcode} · ${filter}`,
    problem: slots === 0 ? (vm.problem || 'No VM slot is ready.') : null,
  };
}

/**
 * A VM Mac's readiness checklist (`report.vm`): `{ ready, command, rows }`. `rows` are `{ id, title, ok, required,
 * detail, command }`; `command` is the one to run first (the first failing required row's), and a row repeats a
 * command only when it is another one. A worker older than the checklist sends only its first problem, shown as one
 * row.
 */
function vmChecklist(vm) {
  const ready = (vm?.slots ?? 0) > 0;
  // The image being made for a new Xcode has a note of its own (`xcodeDrift`).
  const checks = (Array.isArray(vm?.checks) ? vm.checks : []).filter((check) => check.id !== 'imageBuild' || !vm.imageBuild);
  let rows = checks.map((check) => ({
    id: String(check.id ?? ''),
    title: String(check.title ?? ''),
    ok: Boolean(check.ok),
    required: check.required !== false,
    detail: String(check.detail ?? ''),
    command: check.ok ? null : check.command || null,
  }));
  if (rows.length === 0 && !ready) {
    rows = [{ id: 'problem', title: 'VM builds', ok: false, required: true, detail: vm?.problem || 'No VM slot is ready.', command: null }];
  }
  const first = rows.find((row) => row.required && !row.ok && row.command);
  const command = first?.command ?? null;
  // The one command fixes every row, so a detail's own "run `…`" would only repeat a second command.
  const detail = (text) => (command ? text.replace(/: run `[^`]+`$/, '') : text);
  return {
    ready, command,
    rows: rows.map((row) => ({ ...row, detail: detail(row.detail), command: row.command === command ? null : row.command })),
  };
}

/**
 * The warning a Mac's card shows about who builds there, or null: a local Mac builds as its owner, so a build can
 * read their files; a VM Mac builds as `builder` in a fresh VM that cannot see the host. On Apple silicon it names
 * the command that turns VM builds on. An older worker that does not say gets none. `{ title, note, command }`.
 */
function buildUserWarning(report) {
  const user = report?.runningUser;
  if (report?.vm || !user) return null;
  const appleSilicon = (report.chip ?? '').startsWith('Apple');
  return {
    title: `Builds run as ${user}`,
    note: `A build on this Mac can read ${user}'s files.`
      + (appleSilicon ? ' To build each one in a fresh macOS VM instead, run this in Terminal on this Mac:' : ''),
    command: appleSilicon ? 'sudo ~/.local/bin/hangar-worker vm setup' : null,
  };
}

/**
 * On a VM Mac, the host's Xcodes that no image was built from (by build, else by version), newest first, as the
 * card's note: `{ title, note, command, progress }`, or null. Jobs get the images' Xcode, so a new Xcode on the Mac is
 * used only once an image is built from it. The worker builds it by itself for the Mac's main Xcode and says how far it
 * is (`vm.imageBuild`): `progress` is true while there is nothing for the owner to do. The command is for a build that
 * keeps failing, an Xcode kept next to the main one, and a worker from before it did this.
 */
function xcodeDrift(report, { paused = false, now = new Date() } = {}) {
  const vm = report?.vm;
  if (!vm) return null;
  const images = (vm.images ?? []).filter((image) => image.xcode);
  const missing = (report.xcodes ?? [])
    .filter((xcode) => !images.some((image) => (image.xcodeBuild ? image.xcodeBuild === xcode.build : image.xcode === xcode.version)))
    .sort((a, b) => b.version.localeCompare(a.version, 'en', { numeric: true }));
  if (missing.length === 0 || images.length === 0) return null;
  const making = vm.imageBuild;
  if (making?.xcode) {
    const others = `Builds asking for Xcode ${making.xcode} wait for it; the others use the images there are.`;
    if (making.state === 'failed') {
      const next = making.nextAttemptAt ? new Date(making.nextAttemptAt) : null;
      const retry = next && next > now
        ? `The worker tries again at ${attemptTime.format(next)}. `
        : 'The worker looks again every minute. ';
      return {
        title: `The VM image for Xcode ${making.xcode} could not be built`,
        note: `${sentence(making.error || 'Unknown error')} ${retry.trim()}${making.setupHelps === false ? '' : ' To do it by hand, pause builds and run:'}`,
        command: making.setupHelps === false ? null : vm.setupCommand ?? null, progress: false,
      };
    }
    if (making.state === 'savingStates') {
      return {
        title: `Finishing the VM image for Xcode ${making.xcode}`,
        note: 'Builds can use it already; the worker is saving its VMs’ states.', command: null, progress: true,
      };
    }
    if (making.state === 'waiting' && paused) {
      return {
        title: `Xcode ${making.xcode} has no VM image yet`,
        note: 'The worker builds one once you resume builds.', command: null, progress: true,
      };
    }
    return making.state === 'waiting'
      ? { title: `About to build the VM image for Xcode ${making.xcode}`, note: `The worker starts as soon as Xcode is fully installed and a VM is free. ${others}`, command: null, progress: true }
      : { title: `Building the VM image for Xcode ${making.xcode}`, note: `The worker does this by itself, usually in 10 to 20 minutes. ${others}`, command: null, progress: true };
  }
  const newest = missing[0];
  const versions = joinList(missing.map((xcode) => xcode.version));
  let command = vm.setupCommand ?? null;
  if (command && newest.path && newest.path !== '/Applications/Xcode.app') command += ` --xcode ${shellQuote(newest.path)}`;
  return {
    title: `Xcode ${versions} on this Mac ${missing.length === 1 ? 'has' : 'have'} no VM image yet`,
    note: newest.path && newest.path !== '/Applications/Xcode.app'
      ? `The worker looks after the Mac’s main Xcode only. If a workflow needs ${newest.version}, pause builds and run this (about 10 minutes; the worker restarts at the end):`
      : 'The worker builds one by itself within a few minutes. If this is still here in half an hour, pause builds and run this (about 10 minutes; the worker restarts at the end):',
    command, progress: false,
  };
}

/**
 * What is wrong with the Mac's own Xcodes (`report.xcodes[].problem`), as notes like `xcodeDrift`'s:
 * `{ title, note, command, progress, lasting }`, with the exact command when the owner can fix it, and in `lasting`
 * (`{ note, command }`) the one that has the Mac do it by itself from then on. Only some of it keeps jobs
 * away (`XcodeProblem.blocks`); the rest is a warning.
 */
function xcodeProblems(report) {
  const blocking = report?.vm
    ? 'Archives that this Mac would export with it wait or go to another Mac.'
    : 'Builds that would use it wait or go to another Mac.';
  return (report?.xcodes ?? []).filter((xcode) => xcode.problem).map(({ version, problem }) => {
    const progress = problem.state === 'installing' || problem.state === 'preparing';
    const effect = progress || problem.state === 'license' || problem.state === 'broken' ? blocking : 'Builds go on with it.';
    const run = problem.state === 'firstLaunch' ? 'If builds fail with it, run this' : 'Run this';
    return {
      title: `Xcode ${version} ${problem.detail || 'cannot be used'}`,
      note: problem.command ? `${effect} ${run} in Terminal on this Mac; the worker notices by itself:` : effect,
      command: problem.command ?? null, progress,
      lasting: problem.lastingCommand
        ? { note: 'Or run this once: Hangar then accepts this and every later Xcode license on this Mac in your name, without asking:', command: problem.lastingCommand }
        : null,
    };
  });
}

const attemptTime = new Intl.DateTimeFormat('en', { hour: 'numeric', minute: '2-digit' });

/** An error message as a sentence of its own. */
function sentence(text) {
  const start = text.charAt(0).toUpperCase() + text.slice(1);
  return /[.!?]$/.test(start) ? start : `${start}.`;
}

/** A path as a shell word: quoted only when it needs to be. */
function shellQuote(text) {
  return /^[A-Za-z0-9/._+:@%=,-]+$/.test(text) ? text : `'${text.replace(/'/g, `'\\''`)}'`;
}

const signingDay = new Intl.DateTimeFormat('en', { year: 'numeric', month: 'short', day: 'numeric' });

/**
 * What a VM Mac's archives sign with (`signing` is `GET /signing`, null until known): `{ ok, text, link }`, or null.
 * `link` is true when the fix is in Settings › Signing.
 */
function vmSigningLine(vm, signing) {
  if (!vm) return null;
  if (vm.ownIdentity) return { ok: true, text: 'Signs with its own certificate (vm identity on this Mac)', link: false };
  if (!signing) return null;
  const until = signing.identity ? signingDay.format(new Date(signing.identity.expiresAt)) : null;
  switch (signing.state) {
    case 'active': return { ok: true, text: `Signs with Hangar’s certificate (until ${until})`, link: false };
    case 'expiring': return { ok: false, text: `Hangar’s certificate expires on ${until}. Renew it in`, link: true };
    case 'expired': return { ok: false, text: `Hangar’s certificate expired on ${until}, so archives wait. Renew it in`, link: true };
    default: return { ok: false, text: 'Archives wait for a signing certificate. Create it once in', link: true };
  }
}

/** "a", "a and b", "a, b and c". */
function joinList(items) {
  if (items.length <= 1) return items.join('');
  return `${items.slice(0, -1).join(', ')} and ${items[items.length - 1]}`;
}

export { buildUserWarning, deployMachineLine, isOnline, isServerMac, loadText, pauseButtonLabel, pauseToast, vmChecklist, vmLine, vmSigningLine, xcodeDrift, xcodeProblems };
