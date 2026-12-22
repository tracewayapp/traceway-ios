// node --test FieldTest/harness/test/process.test.mjs
//
// Process a hand-made artifact with the vendored ledger exporter. The
// result files and numbers can be checked without a separate tools checkout.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { counterAt, networkMetrics, percentile, probeMetrics, splitProbe } from '../lib.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const scratch = mkdtempSync(join(process.env.FM_TEST_TMP || tmpdir(), 'fm-ios-harness-'));
const artifacts = join(scratch, 'artifacts');
const results = join(scratch, 'results');
execFileSync('node', [join(here, 'make-artifact.mjs'), artifacts]);
function addRun(name, flags, relaunch, readyAt) {
  const dir = join(artifacts, 'fieldtest-ios-smoke-smoke', 'runs', `ios-S5-${name}`);
  mkdirSync(dir);
  writeFileSync(join(dir, 'driver.json'), JSON.stringify({
    scenario: 'S5', variant: 'stream-img', t0EpochMs: 1000, endEpochMs: 91000, flags,
    steps: [{ do: 'tap', lateMs: 0 }],
  }));
  if (relaunch) writeFileSync(join(dir, 'relaunch.json'), JSON.stringify(relaunch));
  if (readyAt) writeFileSync(join(dir, 'relaunch-markers.jsonl'), JSON.stringify({ name: 'FM_READY', epochMs: readyAt }));
}
const failures = ['waitFor-failed', 'element-missing', 'type-skipped', 'pick-failed', 'reveal-failed', 'invalid'];
for (const flag of failures) addRun(flag, [flag]);
const expiry = { startEpochMs: 120000, endEpochMs: 147000, launchStatus: 0, homeStatus: 0, terminateStatus: 0 };
addRun('success', ['paste-typed', 't0-approx'], expiry, 120300);
addRun('launch', [], { ...expiry, launchStatus: 1 });
addRun('background', [], { ...expiry, homeStatus: 1 }, 120300);
addRun('no-ready', [], expiry);
addRun('stale-ready', [], expiry, 1000);

// The sampler records a process exit on a deliberate kill as well as a crash.
// Exercise the same files as XCUITest, including an early and a second exit.
function addRestartRun(scenario, name, exits, { ready = true, lateMs = 0, trigger = true } = {}) {
  const dir = join(artifacts, 'fieldtest-ios-smoke-smoke', 'runs', `ios-${scenario}-${name}`);
  mkdirSync(dir);
  const crash = scenario === 'S7b';
  const steps = [
    { i: 0, do: crash ? 'tap' : 'kill', startEpochMs: 4000, endEpochMs: 5100, lateMs: 0 },
    { i: 1, do: 'relaunch', startEpochMs: 5500, endEpochMs: 9000, lateMs },
  ];
  writeFileSync(join(dir, 'driver.json'), JSON.stringify({
    scenario, variant: 'stream-img', t0EpochMs: 1000, endEpochMs: 20000, steps, flags: [],
  }));
  if (crash && trigger) writeFileSync(join(dir, 'actions.json'), JSON.stringify([
    { step: 0, do: 'tap', id: 'fm-diag-unhandled', epochMs: 4200, endEpochMs: 5000 },
  ]));
  const markers = [{ name: 'FM_READY', epochMs: 1000 }];
  if (ready) markers.push({ name: 'FM_READY', epochMs: 9200 });
  writeFileSync(join(dir, 'markers.jsonl'), markers.map(m => JSON.stringify(m)).join('\n'));
  writeFileSync(join(dir, 'host-samples.jsonl'), exits.map((epochMs, pid) =>
    JSON.stringify({ epochMs, pid: pid + 50, gone: true })).join('\n'));
}
for (const scenario of ['S7b', 'S7e']) {
  addRestartRun(scenario, 'planned', [4500, 20400]);
  addRestartRun(scenario, 'before', [3500]);
  addRestartRun(scenario, 'after', [4500, 11000]);
  addRestartRun(scenario, 'second', [4500, 6800]);
  addRestartRun(scenario, 'unready', [4500], { ready: false });
  addRestartRun(scenario, 'slow', [4500], { lateMs: 2200 });
}
addRestartRun('S7b', 'untapped', [4500], { trigger: false });

// Exercise the actual marker reader and processor without an Apple simulator.
const bin = join(scratch, 'bin');
mkdirSync(bin);
writeFileSync(join(bin, 'sleep'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
writeFileSync(join(bin, 'xcrun'), `#!/bin/sh
if [ "$2" = launch ] && [ "$3" = --terminate-running-process ]; then
  printf '%s\\n' "$MARKERS" > "$OUT/markers.jsonl"
elif [ "$2" = io ]; then
  [ "$CASE" = shot ] && exit 1
  [ "$CASE" = empty ] && { : > "$5"; exit 0; }
  [ "$CASE" = absent ] && exit 0
  printf 'fixture' > "$5"
elif [ "$2" = terminate ] && [ "$CASE" = ending ]; then
  exit 1
fi
`, { mode: 0o755 });
const journey = join(scratch, 'journey.json');
writeFileSync(journey, JSON.stringify({ scenarios: { S5: { durationMs: 2000, steps: [
  { do: 'checkpoint', name: 'checkout' }, { do: 'checkpoint', name: 'other', platforms: ['android'] },
] } } }));
const autopilotFailures = {
  ready: 'no-ready', missing: 'checkpoint-mismatch', duplicate: 'checkpoint-mismatch',
  shot: 'screenshot-failed', absent: 'screenshot-failed', empty: 'screenshot-failed', ending: 'ending-failed',
};
for (const name of ['complete', ...Object.keys(autopilotFailures)]) {
  const run = `ios-S5-auto-${name}`;
  const out = join(artifacts, 'fieldtest-ios-smoke-smoke', 'runs', run);
  const lines = [
    ...(name === 'ready' ? [] : [{ name: 'FM_READY', epochMs: 1000 }]),
    ...(name === 'missing' ? [] : [{ name: 'FM_CP', detail: 'checkout', epochMs: 1500 }]),
    ...(name === 'duplicate' ? [{ name: 'FM_CP', detail: 'checkout', epochMs: 1500 }] : []),
    { name: 'FM_CP', detail: 'mark:done', epochMs: 2000 },
    { name: 'FM_DONE', epochMs: 3000 },
  ];
  execFileSync(process.execPath, [join(here, '../../ci/autopilot.mjs'), '--udid', 'test', '--app', 'test.app',
    '--run', run, '--scenario', 'S5', '--out', out, '--journey', journey], {
    env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, OUT: out, CASE: name,
      MARKERS: lines.map((line) => JSON.stringify(line)).join('\n') }, stdio: 'pipe', timeout: 5000,
  });
}
const legacy = join(artifacts, 'fieldtest-ios-smoke-smoke', 'runs', 'ios-S5-auto-legacy');
mkdirSync(legacy);
writeFileSync(join(legacy, 'driver.json'), JSON.stringify({
  scenario: 'S5', evidence: true, driver: 'autopilot (no XCUITest)', doneEpochMs: 3000, t0EpochMs: null, flags: [],
}));
execFileSync('node', [join(here, '..', 'process.mjs'), '--campaign', 'FT-TEST', '--artifacts', artifacts,
  '--results', results, '--tools', join(here, '..', '..', 'shared'),
  '--no-forward', '--no-align', '--no-check', '--no-render', '--no-stats'], { stdio: 'pipe' });
const ios = join(results, 'ios');
const json = (path) => JSON.parse(readFileSync(join(ios, path), 'utf8'));

test('a failed export never leaves an unredacted request in the results', () => {
  const input = join(scratch, 'interrupted-input');
  const dest = join(scratch, 'interrupted-output');
  const run = 'ios-S6-stream-img-ev-0003';
  execFileSync('node', [join(here, 'make-artifact.mjs'), input]);
  const raw = join(input, 'fieldtest-ios-smoke-smoke', 'ledger');
  writeFileSync(join(raw, run + '.forward.jsonl'), '{"headers":{"authorization":"private-test-token"');
  assert.throws(() => execFileSync('node', [join(here, '..', 'process.mjs'), '--campaign', 'FT-TEST',
    '--artifacts', input, '--results', dest, '--tools', join(here, '..', '..', 'shared'),
    '--only', run, '--no-forward', '--no-align', '--no-check', '--no-render', '--no-stats'], { stdio: 'pipe' }), error => {
    const text = error.stderr.toString();
    return text.includes('.forward.jsonl') && !text.includes('private-test-token');
  });
  assert.equal(existsSync(join(dest, 'ios', 'evidence', run, 'ledger.jsonl')), false);
  assert.match(readFileSync(join(raw, run + '.jsonl'), 'utf8'), /private-test-token/);
});

test('lib: interpolation and percentiles', () => {
  const samples = [{ epochMs: 0, v: 0 }, { epochMs: 1000, v: 100 }];
  assert.equal(counterAt(samples, 'v', 250), 25);
  assert.equal(counterAt(samples, 'v', -5), 0);
  assert.equal(counterAt(samples, 'v', 5000), 100);
  assert.equal(percentile([1, 2, 3, 4], 50), 2.5);
  assert.deepEqual(networkMetrics([{ path: '/api/recordings', wireBytes: 2048 }, { path: '/fx/api/x', wireBytes: 9 }], 60)['M-NET-2'],
    { '/api/recordings': 1 });
});

test('lib: probe metrics of a steady 25 % process', () => {
  const header = { probe: 1, maxFps: 60 };
  const samples = Array.from({ length: 100 }, (_, s) => ({ epochMs: s * 1000, cpuUserMs: s * 200, cpuSysMs: s * 50,
    mainUserMs: s * 80, mainSysMs: s * 20, footprintKb: 102_400, frames: [16_667, 16_667] }));
  const { metrics } = probeMetrics(splitProbe([header, ...samples]), 10_000, 80_000, 'S0');
  assert.equal(metrics['M-CPU-1'], 17.5);
  assert.equal(metrics['M-CPU-2'], 25);
  assert.equal(metrics['M-CPU-3'], 7);
  assert.equal(metrics['M-CPU-5'], 25);
  assert.equal(metrics['M-MEM-1'], 100);
  assert.equal(metrics['M-FR-2'], 0);
});

test('a measured run', () => {
  const run = json('runs/ios-S1-off-b01-0001/run.json');
  assert.equal(run.platform, 'ios');
  assert.equal(run.scenario, 'S1');
  assert.equal(run.variant, 'off');
  assert.equal(run.block, 1);
  assert.equal(run.valid, true);
  assert.deepEqual(run.flags, ['capture-mode']);
  assert.equal(run.metrics['M-CPU-1'], 18.75);
  assert.equal(run.metrics['M-CPU-2'], 25);
  assert.equal(run.metrics['M-CPU-3'], 7.5);
  assert.equal(run.metrics['M-MEM-1'], 120);
  assert.equal(run.metrics['M-MEM-2'], 120);
  assert.equal(run.metrics['M-FR-3'], 1);
  assert.equal(run.metrics['M-FR-4'], 800);
  assert.equal(run.metrics['M-FR-1'].p50, 16.67);
  assert.equal(run.metrics['M-ST-1'], 1900);
  assert.equal(run.metrics['M-NET-1'].totalKb, 0);
  assert.equal(run.build.appBuildId, 'gh-42-1');
  assert.deepEqual(run.device, { width: 440, height: 956, scale: 3 });
  assert.equal(run.journeyHash, 'sha256:j');
  for (const file of ['samples.jsonl', 'probe.json', 'checkpoints.json', 'ledger.jsonl', 'fxlog.jsonl', 'app.log', 'actions.json']) {
    assert.ok(existsSync(join(ios, 'runs/ios-S1-off-b01-0001', file)), file);
  }
  const samples = readFileSync(join(ios, 'runs/ios-S1-off-b01-0001/samples.jsonl'), 'utf8').trim().split('\n').map(JSON.parse);
  assert.equal(samples[0].t < 0, true);
  assert.equal(samples.find((s) => s.t >= 0).hostRssKb, 160_000);
  assert.match(readFileSync(join(ios, 'runs/ios-S1-off-b01-0001/app.log'), 'utf8'), /FM log 1/);
});

test('a finished driver cannot hide failed actions', () => {
  for (const flag of failures) {
    const run = json(`runs/ios-S5-${flag}/run.json`);
    assert.equal(run.valid, false, flag);
    assert.ok(run.flags.includes('invalid'), flag);
    assert.ok(run.driver.reasons.includes(flag), flag);
  }
});

test('a complete autopilot run needs only the applicable checkpoints', () => {
  const run = json('evidence/ios-S5-auto-complete/run.json');
  assert.equal(run.valid, true);
  assert.equal(json('evidence/ios-S5-auto-complete/checkpoints.json').length, 1);
});

for (const [name, reason] of Object.entries({ ...autopilotFailures, legacy: 'no-ready' })) {
  test(`FM_DONE cannot hide an incomplete autopilot run (${name})`, () => {
    const run = json(`evidence/ios-S5-auto-${name}/run.json`);
    assert.equal(run.valid, false);
    assert.ok(run.flags.includes('invalid'));
    assert.ok(run.driver.reasons.includes(reason));
  });
}

test('the expiry launch must open the app, reach readiness and go to the background', () => {
  assert.equal(json('runs/ios-S5-success/run.json').valid, true);
  for (const key of ['launch', 'background', 'no-ready', 'stale-ready']) {
    const run = json(`runs/ios-S5-${key}/run.json`);
    assert.equal(run.valid, false, key);
    assert.ok(run.driver.reasons.includes('relaunch-failed'), key);
  }
});

for (const scenario of ['S7b', 'S7e']) {
  test(`${scenario} allows one scheduled exit followed by a ready app`, () => {
    const run = name => json(`runs/ios-${scenario}-${name}/run.json`);
    assert.equal(run('planned').valid, true);
    assert.deepEqual(run('slow').flags, ['capture-mode', 'late']);
    assert.equal(run('slow').valid, false);
    assert.equal(run('unready').valid, false);
    assert.ok(run('unready').driver.reasons.includes('relaunch-failed'));
  });

  test(`${scenario} still reports unexpected exits`, () => {
    for (const key of ['before', 'after', 'second', ...(scenario === 'S7b' ? ['untapped'] : [])]) {
      const result = json(`runs/ios-${scenario}-${key}/run.json`);
      assert.equal(result.valid, false, key);
      assert.ok(result.flags.includes('crashed'), key);
    }
  });
}

test('a late run is invalid and flagged', () => {
  const run = json('runs/ios-S1-off2-b01-0002/run.json');
  assert.equal(run.valid, false);
  assert.deepEqual(run.flags, ['capture-mode', 'late']);
  assert.equal(run.driver.maxLateActingMs, 1700);
});

test('a late checkpoint alone does not make a run late (iOS platform note)', () => {
  const run = json('runs/ios-S1-off-b01-0001/run.json');
  assert.equal(run.valid, true);
  assert.equal(run.driver.maxLateMs, 300);
  assert.equal(run.driver.maxLateActingMs, 300);
  assert.equal(run.driver.stepsLate, 0);
});

test('an evidence run', () => {
  const dir = 'evidence/ios-S6-stream-img-ev-0003';
  const run = json(`${dir}/run.json`);
  assert.equal(run.evidence, true);
  assert.equal(run.sessionId, 'session-0003');
  assert.equal(run.metrics['M-NET-1'].totalKb, 32);
  assert.equal(run.metrics['M-NET-2']['/api/recordings'], 1);
  assert.equal(run.metrics['M-SDK-4'].averageMs, 3.42);
  assert.ok(existsSync(join(ios, dir, 'screen.mp4')));
  assert.ok(existsSync(join(ios, dir, 'app/s6-home.png')));
  assert.ok(existsSync(join(ios, dir, 'ledger-bodies/000002.bin')));
  const exported = readFileSync(join(ios, dir, 'ledger.jsonl'), 'utf8');
  assert.doesNotMatch(exported, /private-test-token/);
  assert.match(exported, /application\/json/);
  assert.equal(json(`${dir}/screen.json`).startEpochMs, 1_795_000_000_000 + 2_000_000 - 1900);
  assert.equal(json(`${dir}/screen.json`).file, 'screen.mp4');
  assert.deepEqual(Object.keys(json(`${dir}/boxes.json`)), ['s6-home']);
});

test('startup launches', () => {
  const clean = json('runs/ios-S0startup-off-clean-1-aaaa/run.json');
  assert.equal(clean.scenario, 'S0-startup');
  assert.equal(clean.metrics['M-ST-1'], 400);
  const restored = json('runs/ios-S0startup-core-restored-1-bbbb/run.json');
  assert.equal(restored.scenario, 'S0-startup-restored');
  assert.equal(restored.metrics['M-ST-2'], undefined);
});

test('exports strip project tokens from launch settings and log copies', () => {
  const run = join(results, 'ios@stack/runs/ios-S4stack-core-b00-0004');
  for (const name of ['run.json', 'runner.json', 'driver.log', 'xcodebuild.log']) {
    assert.doesNotMatch(readFileSync(join(run, name), 'utf8'), /private-launch-token/, name);
  }
  const plan = 'fieldtest-ios-smoke-smoke/plan.json';
  assert.doesNotMatch(readFileSync(join(ios, 'ci/local', plan), 'utf8'), /private-launch-token/);
  assert.match(readFileSync(join(artifacts, plan), 'utf8'), /private-launch-token/);
  assert.match(readFileSync(join(run, 'driver.log'), 'utf8'), /-fmToolkit stack/);
});

test('a sweep run goes to its own platform folder, flagged warm-up', () => {
  const run = JSON.parse(readFileSync(join(results, 'ios@stack/runs/ios-S4stack-core-b00-0004/run.json'), 'utf8'));
  assert.equal(run.platform, 'ios@stack');
  assert.equal(run.scenario, 'S4');
  assert.deepEqual(run.flags, ['capture-mode', 'warmup']);
  assert.match(run.target, /-fmToolkit stack/);
  assert.equal(run.metrics['M-NET-2']['/api/recordings'], 1);
});
