#!/usr/bin/env node
'use strict';

const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const vm = require('vm');
const http = require('http');
const { createRequire } = require('module');
const { spawnSync, execFile } = require('child_process');
const tagsModule = require('./amdc_tags_dict');
const { normalizeTags, validateTags } = tagsModule;
const CURRENT_CATEGORIES = [
  '休闲', '超休闲', 'Customization & Ringtones', 'Antivirus & Security',
  'File Management', 'PDF Editors & Docusign', 'Browsers & Search Engines',
];

// Model the incident (1493 -> 961: remove 539 IP tags, add seven app tags)
// without binding the regression to the mutable production dictionary.
const reference = [
  { id: 3, name: 'Games', type: 'domain', parent_ids: [] },
  { id: 126, name: 'Hypercasual', type: 'meta', parent_ids: [] },
  { id: 243572, name: 'Casual', type: 'meta', parent_ids: [] },
  { id: 9, name: 'Apps', type: 'domain', parent_ids: [] },
  { id: 244792, name: 'Software', type: 'apps', parent_ids: [9] },
  { id: 115, name: 'Tools', type: 'apps', parent_ids: [244792] },
  { id: 76, name: 'Customization & Ringtones', type: 'apps', parent_ids: [115] },
  { id: 119, name: 'Antivirus & Security', type: 'apps', parent_ids: [244792] },
  { id: 243469, name: 'File Management', type: 'apps', parent_ids: [115] },
  { id: 27, name: 'Business & Productivity Software', type: 'apps', parent_ids: [244792] },
  { id: 244699, name: 'PDF Editors & Docusign', type: 'apps', parent_ids: [27] },
  { id: 116, name: 'Browsers & Search Engines', type: 'apps', parent_ids: [115] },
  { id: 77, name: 'Wallpapers', type: 'apps', parent_ids: [76] },
  { id: 243528, name: 'Launcher', type: 'apps', parent_ids: [76] },
  { id: 243477, name: 'Recovery', type: 'apps', parent_ids: [115] },
];
for (let i = 0; reference.length < 954; i++) {
  reference.push({ id: 1000000 + i, name: `Existing app tag ${i}`, type: 'apps', parent_ids: [] });
}
for (let i = 0; reference.length < 1493; i++) {
  reference.push({ id: 2000000 + i, name: `Old IP tag ${i}`, type: 'ip', parent_ids: [] });
}
for (const tag of reference) Object.assign(tag, { status: 3, score: 100 });
const legacyReference = reference.map(({ status, score, ...tag }) => tag);
const reduced = reference.filter(tag => tag.type !== 'ip').map(tag => ({ ...tag, status: 3, score: 100 }));
for (let i = 0; reduced.length < 961; i++) {
  reduced.push({ id: 900000 + i, name: `New app tag ${i}`, type: 'apps', parent_ids: [], status: 3, score: 0 });
}
const copy = value => JSON.parse(JSON.stringify(value));
assert.strictEqual(reduced.length, 961);
assert.doesNotThrow(() => validateTags(legacyReference.slice(0, 12)), 'legacy offline dictionaries remain usable');
assert.doesNotThrow(() => validateTags(reference.slice(0, 12)), 'only required tags and their ancestors are mandatory');
assert.throws(() => validateTags(legacyReference.slice(0, 12), { requireStatus: true }), /tag status missing/);
assert.doesNotThrow(() => validateTags(reduced));
assert.doesNotThrow(() => validateTags(reduced, { requireActive: true, requireStatus: true }));
const warnings = validateTags(reduced, { previousCount: reference.length });
assert.strictEqual(warnings.length, 1);
assert.match(warnings[0], /1493 -> 961/);
assert.deepStrictEqual(validateTags(reduced, { previousCount: 961 }), []);
assert.deepStrictEqual(validateTags(reference, { previousCount: 961 }), []);
assert.throws(() => validateTags([]), /non-empty array/);
assert.throws(() => validateTags({}), /non-empty array/);
assert.throws(() => validateTags(reference.filter(tag => tag.id !== 76)), /required category tag ids missing: 76/);
for (const bad of [null, undefined, { id: 900001, name: '', type: 'apps', parent_ids: [] },
  { id: 900001, name: 'Invalid parent', type: 'apps', parent_ids: ['9'] }]) {
  assert.throws(() => validateTags([...reduced, bad]), /invalid normalized tag row/);
}
assert.throws(() => validateTags([...reduced, reduced[0]]), /duplicate normalized tag ids/);
assert.throws(() => validateTags(reduced, { requiredIds: ['76'] }), /integer array/);
for (const patch of [{ status: '3' }, { status: 3.5 }, { status: null }, { score: '0' },
  { score: -1 }, { score: null }, { score: Infinity }]) {
  const malformed = copy(reduced);
  Object.assign(malformed.find(tag => tag.id === 76), patch);
  assert.throws(() => validateTags(malformed), /invalid normalized tag row/);
}

const inactive = copy(reduced);
for (const id of [76, 119]) Object.assign(inactive.find(tag => tag.id === id), { status: 2, score: 0 });
const inactiveWarnings = validateTags(inactive, { previousCount: 1493, requireStatus: true });
assert.strictEqual(inactiveWarnings.length, 2, 'inactive tag warning must retain the count-decrease warning');
assert.match(inactiveWarnings[0], /1493 -> 961/);
assert.match(inactiveWarnings[1], /76 \(Customization & Ringtones, status=2\)/);
assert.match(inactiveWarnings[1], /119 \(Antivirus & Security, status=2\)/);
assert.throws(() => validateTags(inactive, { requireActive: true, requireStatus: true }), /上游标签已停用/);
const cleanerIds = [9, 244792, 115, 243469];
assert.doesNotThrow(() => validateTags(inactive, {
  requiredIds: cleanerIds, requireActive: true, requireStatus: true,
}), 'inactive unselected categories must not block a selected active category');
assert.doesNotThrow(() => validateTags(reduced.filter(tag => cleanerIds.includes(tag.id)), {
  requiredIds: cleanerIds, requireActive: true, requireStatus: true,
}));
assert.throws(() => validateTags(inactive, {
  requiredIds: [76], requireActive: true, requireStatus: true,
}), /76 \(Customization & Ringtones, status=2\)/);
const inactiveAncestor = copy(reduced);
inactiveAncestor.find(tag => tag.id === 244792).status = 2;
assert.throws(() => validateTags(inactiveAncestor, {
  requiredIds: [76], requireActive: true, requireStatus: true,
}), /244792 \(Software, status=2\)/);
const ancestorStatusMissing = copy(reduced);
delete ancestorStatusMissing.find(tag => tag.id === 244792).status;
assert.throws(() => validateTags(ancestorStatusMissing, {
  requiredIds: [76], requireActive: true, requireStatus: true,
}), /status missing: 244792/);

const missingAncestor = copy(reduced);
 missingAncestor.find(tag => tag.id === 76).parent_ids = [999999];
assert.throws(() => validateTags(missingAncestor), /parent id missing: 999999/);
const missingGrandparent = copy(reduced);
 missingGrandparent.find(tag => tag.id === 76).parent_ids = [999998];
missingGrandparent.push({ id: 999998, name: 'Ancestor', type: 'apps', parent_ids: [999999] });
assert.throws(() => validateTags(missingGrandparent), /parent id missing: 999999/);
const selfCycle = copy(reduced);
 selfCycle.find(tag => tag.id === 76).parent_ids = [76];
assert.throws(() => validateTags(selfCycle), /parent cycle/);
const cycle = copy(reduced);
 cycle.find(tag => tag.id === 244792).parent_ids = [76];
assert.throws(() => validateTags(cycle), /parent cycle/);
assert.doesNotThrow(() => validateTags([
  ...reduced, { id: 999997, name: 'Unrelated tag', type: 'ip', parent_ids: [999999] },
]));

for (const payload of [reduced, { data: reduced }, { data: { tags: reduced } }, { tags: reduced }]) {
  const normalized = normalizeTags(payload);
  assert.strictEqual(normalized.length, 961);
  assert.doesNotThrow(() => validateTags(normalized));
  assert.strictEqual(normalized.find(tag => tag.id === 76).status, 3);
  assert.strictEqual(normalized.find(tag => tag.id === 76).score, 100);
}
const merged = normalizeTags({ data: [
  { id: 10, name: 'Parent', children: [{ tag_id: 11, title: 'Child', status: 2, score: 0 }] },
  { tagId: 11, label: 'Child', parentIds: [12] },
] });
assert.strictEqual(merged.length, 2);
assert.deepStrictEqual(merged.find(tag => tag.id === 11).parent_ids, [10, 12]);
assert.strictEqual(merged.find(tag => tag.id === 11).status, 2);
assert.strictEqual(merged.find(tag => tag.id === 11).score, 0);
assert.ok(!Object.prototype.hasOwnProperty.call(merged.find(tag => tag.id === 10), 'status'));
const newerMetadata = normalizeTags([
  { id: 11, name: 'Child', status: 3, score: 100 },
  { id: 11, name: 'Child', status: 2, score: 0 },
]);
assert.strictEqual(newerMetadata[0].status, 2);
assert.strictEqual(newerMetadata[0].score, 0);
assert.throws(() => normalizeTags({ data: {} }), /does not contain an array/);

async function testDictionaryRefresh() {
  const projectDir = fs.mkdtempSync(path.join(os.tmpdir(), 'amdc-tags-refresh-'));
  let payload = { data: inactive };
  const server = http.createServer((req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify(payload));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  try {
    const profileDir = path.join(projectDir, '.amdc-userdata');
    fs.mkdirSync(profileDir);
    fs.writeFileSync(path.join(profileDir, 'amdc-token.json'), JSON.stringify({ token: 'test-token' }));
    const dictionaryPath = path.join(projectDir, 'tags.json');
    fs.writeFileSync(dictionaryPath, JSON.stringify(reference));
    const args = [path.join(__dirname, 'amdc_tags_dict.js'), '--project-dir', projectDir,
      '--profile', '.amdc-userdata', '--out', dictionaryPath, '--no-browser',
      '--endpoint', `http://127.0.0.1:${server.address().port}/tags`];
    const run = () => new Promise(resolve => execFile(process.execPath, args, {
      encoding: 'utf8', timeout: 5000, windowsHide: true,
    }, (error, stdout, stderr) => resolve({ error, stdout, stderr })));
    const refreshed = await run();
    assert.ifError(refreshed.error);
    assert.match(refreshed.stderr, /1493 -> 961/);
    assert.match(refreshed.stderr, /上游标签已停用/);
    const updated = JSON.parse(fs.readFileSync(dictionaryPath, 'utf8'));
    assert.strictEqual(updated.length, 961);
    assert.strictEqual(updated.find(tag => tag.id === 76).status, 2);
    assert.strictEqual(updated.find(tag => tag.id === 76).score, 0);
    payload = { data: copy(reduced) };
    delete payload.data.find(tag => tag.id === 76).status;
    const rejected = await run();
    assert.ok(rejected.error);
    assert.match(rejected.stderr, /tag status missing/);
    assert.deepStrictEqual(JSON.parse(fs.readFileSync(dictionaryPath, 'utf8')), updated,
      'invalid online payload must not overwrite the last validated dictionary');
  } finally {
    await new Promise(resolve => server.close(resolve));
    fs.rmSync(projectDir, { recursive: true, force: true });
  }
}

async function testWeeklyTagPreflight() {
  const projectDir = fs.mkdtempSync(path.join(os.tmpdir(), 'amdc-tags-preflight-'));
  try {
    const dictionaryPath = path.join(projectDir, 'tags.json');
    fs.writeFileSync(dictionaryPath, JSON.stringify(reference));
    let payload = { data: reduced };
    let calls = 0;
    const weeklyFile = path.join(__dirname, 'amdc-weekly.js');
    const realRequire = createRequire(weeklyFile);
    const context = {
      require(name) {
        if (name === '@playwright/test') return {
          chromium: { launchPersistentContext() { throw new Error('browser launch forbidden'); } },
        };
        if (name === './amdc_tags_dict') return {
          ...tagsModule,
          async fetchTagsPayload() { calls++; return { ok: true, status: 200, payload }; },
        };
        return realRequire(name);
      },
      __dirname, module: { exports: {} }, Buffer, URL,
      console: { log() {}, warn() {}, error() {} },
      process: { pid: process.pid, env: {
        AMDC_PROJECT_DIR: projectDir,
        AMDC_RUN_DIR: path.join(projectDir, 'Cache/run'),
        AMDC_TAGS_DICT: dictionaryPath,
        WEEK_ANCHOR: '2026-10-12', PROGRESS_ONLY: '1',
      } },
    };
    // No entry-point collection: the progress-only branch writes only this temporary project.
    vm.runInNewContext(fs.readFileSync(weeklyFile, 'utf8')
      + '\nmodule.exports = { syncCategoryTagsWithWebsite, loadRunState };', context, { filename: weeklyFile });

    await context.module.exports.syncCategoryTagsWithWebsite('test-token');
    assert.strictEqual(calls, 1);
    let events = context.module.exports.loadRunState()._meta.events;
    const warning = events.find(event => event.level === 'warn' && event.previousCount === 1493);
    assert.strictEqual(warning.currentCount, 961, 'count warning must precede the unchanged-category early return');
    assert.strictEqual(JSON.parse(fs.readFileSync(dictionaryPath, 'utf8')).length, 1493);

    payload = { data: copy(reduced) };
    payload.data.find(tag => tag.id === 76).name = 'Updated personalization';
    await context.module.exports.syncCategoryTagsWithWebsite('test-token');
    const runDictionary = JSON.parse(fs.readFileSync(path.join(projectDir, 'Cache/run/amdc-tags-full.json'), 'utf8'));
    const sharedDictionary = JSON.parse(fs.readFileSync(path.join(projectDir, 'Cache/20261012/amdc-tags-full.json'), 'utf8'));
    assert.strictEqual(runDictionary.length, 961);
    assert.deepStrictEqual(sharedDictionary, runDictionary);
    assert.strictEqual(runDictionary.find(tag => tag.id === 76).name, 'Updated personalization');
    events = context.module.exports.loadRunState()._meta.events;
    assert.ok(events.some(event => event.message === '目标品类 tags 与网站不一致，已重新拉取字典'));

    payload = { data: copy(inactive) };
    await assert.rejects(context.module.exports.syncCategoryTagsWithWebsite('test-token'), /上游标签已停用/);
    assert.deepStrictEqual(JSON.parse(fs.readFileSync(path.join(projectDir, 'Cache/run/amdc-tags-full.json'), 'utf8')),
      runDictionary, 'inactive selected categories must fail before updating the run dictionary');
    payload = { data: copy(reduced) };
    delete payload.data.find(tag => tag.id === 76).status;
    await assert.rejects(context.module.exports.syncCategoryTagsWithWebsite('test-token'), /tag status missing/);

    const statusDictionaryPath = path.join(projectDir, 'status-only-tags.json');
    const oldStatusDictionary = copy(reduced);
    oldStatusDictionary.find(tag => tag.id === 76).status = 2;
    fs.writeFileSync(statusDictionaryPath, JSON.stringify(oldStatusDictionary));
    payload = { data: copy(reduced) };
    const statusContext = {
      ...context, module: { exports: {} },
      process: { pid: process.pid, env: {
        ...context.process.env, AMDC_TAGS_DICT: statusDictionaryPath,
        AMDC_RUN_DIR: path.join(projectDir, 'Cache/status-only'),
      } },
    };
    vm.runInNewContext(fs.readFileSync(weeklyFile, 'utf8')
      + '\nmodule.exports = { syncCategoryTagsWithWebsite, loadRunState };', statusContext, { filename: weeklyFile });
    await statusContext.module.exports.syncCategoryTagsWithWebsite('test-token');
    const statusDictionary = JSON.parse(fs.readFileSync(path.join(projectDir, 'Cache/status-only/amdc-tags-full.json'), 'utf8'));
    assert.deepStrictEqual(statusDictionary, normalizeTags(payload));
    const statusEvents = statusContext.module.exports.loadRunState()._meta.events;
    const statusRefresh = statusEvents.find(event => event.message === '目标品类 tags 与网站不一致，已重新拉取字典');
    assert.ok(statusRefresh, 'a status-only change must not take the unchanged-definition early return');
    assert.deepStrictEqual(Array.from(statusRefresh.mismatchedIds), [76]);

    payload = { data: copy(inactive) };
    const subsetContext = {
      ...context, module: { exports: {} },
      process: { pid: process.pid, env: {
        ...context.process.env,
        AMDC_CATEGORIES: JSON.stringify(CURRENT_CATEGORIES.slice(0, 5)),
        AMDC_RUN_DIR: path.join(projectDir, 'Cache/subset'),
      } },
    };
    assert.throws(() => vm.runInNewContext(fs.readFileSync(weeklyFile, 'utf8')
      + '\nmodule.exports = { syncCategoryTagsWithWebsite, loadRunState };', subsetContext, { filename: weeklyFile }),
    /must exactly match the seven-category scope/);
  } finally {
    fs.rmSync(projectDir, { recursive: true, force: true });
  }
}

function testInitializationFailure({ stopped = false, mixed = false, stopDuringFailure = false } = {}) {
  const projectDir = fs.mkdtempSync(path.join(os.tmpdir(), 'amdc-initialization-failure-'));
  try {
    const stateFile = path.join(projectDir, 'batch-state.json');
    const outputs = ['2026-10-12', '2026-10-05'].map((weekAnchor, index) => ({
      historyId: `test-${index}`, weekAnchor, outputDir: path.join(projectDir, `run-${index}`),
    }));
    const mockFile = path.join(projectDir, 'mock-browser.cjs');
    fs.writeFileSync(mockFile, `
const Module = require('module'), fs = require('fs');
const load = Module._load;
const read = fs.readFileSync;
let failurePending = false, failureStateReads = 0;
function stop(state) {
  state.stopRequested = true; state.state = 'stopped'; state.detail = 'User stopped';
  state.children.forEach(child => { child.state = 'stopped'; });
  return state;
}
fs.readFileSync = function(file, ...args) {
  if (${stopDuringFailure} && failurePending && file === process.env.AMDC_BATCH_STATE_FILE
      && ++failureStateReads === 2) {
    fs.writeFileSync(file, JSON.stringify(stop(JSON.parse(read.call(this, file, 'utf8')))));
  }
  return read.call(this, file, ...args);
};
Module._load = function(name, ...args) {
  if (name !== '@playwright/test') return load.call(this, name, ...args);
  return { chromium: { async launchPersistentContext() {
    const file = process.env.AMDC_BATCH_STATE_FILE;
    const state = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (${stopped}) stop(state);
    if (${mixed}) state.children = ['done','failed','stopped','running','leaderboard_done','starting','queued']
      .map((status, index) => ({historyId: String(index), state: status, detail: 'Keep ' + status}));
    fs.writeFileSync(file, JSON.stringify(state));
    failurePending = true;
    throw new Error('Simulated taxonomy initialization failure');
  } } };
};
global.fetch = () => { throw new Error('network forbidden'); };
`);
    const result = spawnSync(process.execPath, ['--require', mockFile, path.join(__dirname, 'amdc-weekly.js')], {
      cwd: projectDir, windowsHide: true, encoding: 'utf8', timeout: 5000,
      env: {
        ...process.env, CHECK_AUTH: '0', PROGRESS_ONLY: '0', NODE_OPTIONS: '',
        AMDC_PROJECT_DIR: projectDir, AMDC_RUN_DIR: outputs[0].outputDir,
        AMDC_BATCH_MANIFEST: JSON.stringify({ version: 1, batchId: 'test-batch', items: outputs }),
        AMDC_BATCH_ID: 'test-batch', AMDC_BATCH_STATE_FILE: stateFile,
        AMDC_BATCH_EVENT_FILE: '', AMDC_CATEGORIES: JSON.stringify(CURRENT_CATEGORIES),
      },
    });
    if (result.error) throw result.error;
    assert.strictEqual(result.status, 1, result.stderr);
    assert.match(result.stderr, /Simulated taxonomy initialization failure/);
    const state = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
    if (stopped || stopDuringFailure) {
      assert.strictEqual(state.state, 'stopped');
      assert.strictEqual(state.stopRequested, true);
      assert.strictEqual(state.detail, 'User stopped');
      assert.ok(state.children.every(child => child.state === 'stopped'));
      const progress = JSON.parse(fs.readFileSync(path.join(outputs[0].outputDir, 'amdc-progress.json'), 'utf8'));
      assert.notStrictEqual(progress.currentStage, 'failed', 'a rejected failure write must not overwrite progress');
    } else {
      assert.strictEqual(state.state, 'failed');
      const children = mixed ? state.children.slice(3) : state.children;
      assert.ok(children.length >= 2);
      for (const child of children) {
        assert.strictEqual(child.state, 'failed');
        assert.strictEqual(child.exitCode, 1);
        assert.strictEqual(child.finishedAt, state.finishedAt);
        assert.match(child.detail, /Simulated taxonomy initialization failure/);
      }
      if (mixed) assert.deepStrictEqual(state.children.slice(0, 3).map(child => [child.state, child.detail]),
        [['done', 'Keep done'], ['failed', 'Keep failed'], ['stopped', 'Keep stopped']]);
      const progress = JSON.parse(fs.readFileSync(path.join(outputs[0].outputDir, 'amdc-progress.json'), 'utf8'));
      assert.strictEqual(progress.currentStage, 'failed');
      assert.match(progress.stageLabel, /Simulated taxonomy initialization failure/);
    }
  } finally {
    fs.rmSync(projectDir, { recursive: true, force: true });
  }
}

(async () => {
  await testDictionaryRefresh();
  await testWeeklyTagPreflight();
  testInitializationFailure();
  testInitializationFailure({ mixed: true });
  testInitializationFailure({ stopped: true });
  testInitializationFailure({ stopDuringFailure: true });
  console.log('tags preflight and initialization failure contracts ok');
})().catch(error => { console.error(error.stack || error); process.exitCode = 1; });
