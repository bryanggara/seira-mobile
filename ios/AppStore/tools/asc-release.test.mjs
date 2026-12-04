import assert from "node:assert/strict";
import crypto from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { createClient } from "./asc-api.mjs";
import { sameScreenshots } from "./asc-listing.mjs";
import {
  autoSubmitOff,
  checkComplete,
  decideVersion,
  describePlan,
  isUpdate,
  nextBuild,
  openSubmission,
  pickBuild,
  reviewDetailAttributes,
  runSubmit,
  whatsNewPatches,
} from "./asc-release.mjs";

const APP = "app1";
const SECRET = "s3cret-demo-value";
const UPLOAD_HOST = "upload.test";
const md5 = (bytes) => crypto.createHash("md5").update(bytes).digest("hex");

// A small in-memory App Store Connect. It answers only the calls the script makes.
// A localization seeds its screenshot sets as { <displayType>: count | [{ checksum, state }] }.
function fakeAsc(seed = {}) {
  const state = {
    versions: seed.versions ?? [],
    builds: seed.builds ?? [],
    details: seed.details ?? {},
    locs: seed.locs ?? {},
    submissions: seed.submissions ?? [],
    items: seed.items ?? {},
    calls: [],
    next: 100,
    onBuildPoll: seed.onBuildPoll,
    uploadState: seed.uploadState ?? "COMPLETE",
  };
  for (const list of Object.values(state.locs)) {
    for (const l of list) {
      l.shots = Object.fromEntries(
        Object.entries(l.shots ?? {}).map(([type, v]) => [
          type,
          (typeof v === "number" ? Array.from({ length: v }, () => ({ checksum: `old${state.next}`, state: "COMPLETE" })) : v).map((s) => ({ id: `s${state.next++}`, ...s })),
        ]),
      );
    }
  }
  const ok = (data, extra = {}) => ({ status: 200, body: { data, links: {}, ...extra } });
  const noContent = { status: 204 };
  const locOf = (locale) => (state.locs[state.currentVersion] ?? state.locs.default).find((x) => x.locale === locale);
  const allShots = () => Object.values(state.locs).flatMap((list) => list.flatMap((l) => Object.values(l.shots)));
  const shotJson = (s) => ({ id: s.id, attributes: { fileName: s.fileName, sourceFileChecksum: s.checksum, assetDeliveryState: { state: s.state } } });
  const route = (method, url, body) => {
    const u = new URL(url);
    const path = u.pathname;
    const q = u.searchParams;
    let m;
    if (u.host === UPLOAD_HOST) {
      const shot = allShots().flat().find((s) => s.id === path.slice(1));
      shot.uploadedMd5 = md5(body);
      return { status: 200 };
    }
    if (method === "GET" && path === `/v1/apps/${APP}/appStoreVersions`) {
      return ok(state.versions.filter((v) => v.attributes.platform === q.get("filter[platform]")));
    }
    if (method === "POST" && path === "/v1/appStoreVersions") {
      const v = { id: `v${state.next++}`, attributes: { ...body.data.attributes, appStoreState: "PREPARE_FOR_SUBMISSION" } };
      state.versions.push(v);
      return ok(v);
    }
    if (method === "PATCH" && (m = path.match(/^\/v1\/appStoreVersions\/(\w+)$/))) {
      const v = state.versions.find((x) => x.id === m[1]);
      Object.assign(v.attributes, body.data.attributes);
      if (body.data.relationships?.build) v.build = body.data.relationships.build.data.id;
      return ok(v);
    }
    if (method === "GET" && path === "/v1/builds") {
      state.onBuildPoll?.(state);
      return ok(state.builds.filter((b) => b.platform === q.get("filter[preReleaseVersion.platform]") && b.preRelease === q.get("filter[preReleaseVersion.version]")).map((b) => ({ id: b.id, attributes: b.attributes })));
    }
    if (method === "GET" && (m = path.match(/^\/v1\/appStoreVersions\/(\w+)\/appStoreReviewDetail$/))) {
      const d = state.details[m[1]];
      if (!d) return { status: 404, body: { errors: [{ code: "NOT_FOUND", title: "none" }] } };
      return ok({ id: `d-${m[1]}`, attributes: d });
    }
    if (method === "POST" && path === "/v1/appStoreReviewDetails") {
      state.details[body.data.relationships.appStoreVersion.data.id] = body.data.attributes;
      return ok({ id: "d-new" });
    }
    if (method === "GET" && (m = path.match(/^\/v1\/appStoreVersions\/(\w+)\/appStoreVersionLocalizations$/))) {
      return ok((state.locs[m[1]] ?? state.locs.default).map((l) => ({ id: `loc-${l.locale}`, attributes: { locale: l.locale, ...l.attributes } })));
    }
    if (method === "GET" && (m = path.match(/^\/v1\/appStoreVersionLocalizations\/loc-([\w-]+)\/appScreenshotSets$/))) {
      return ok(Object.keys(locOf(m[1]).shots).map((t) => ({ id: `set-${m[1]}-${t}`, attributes: { screenshotDisplayType: t } })));
    }
    if (method === "POST" && path === "/v1/appScreenshotSets") {
      const locale = body.data.relationships.appStoreVersionLocalization.data.id.replace(/^loc-/, "");
      const type = body.data.attributes.screenshotDisplayType;
      locOf(locale).shots[type] = [];
      return ok({ id: `set-${locale}-${type}`, attributes: { screenshotDisplayType: type } });
    }
    if (method === "GET" && (m = path.match(/^\/v1\/appScreenshotSets\/set-([\w-]+?)-(APP_\w+)\/appScreenshots$/))) {
      return ok(locOf(m[1]).shots[m[2]].map(shotJson));
    }
    if (method === "POST" && path === "/v1/appScreenshots") {
      const [, locale, type] = body.data.relationships.appScreenshotSet.data.id.match(/^set-([\w-]+?)-(APP_\w+)$/);
      const { fileName, fileSize } = body.data.attributes;
      const shot = { id: `s${state.next++}`, fileName, checksum: null, state: "AWAITING_UPLOAD" };
      locOf(locale).shots[type].push(shot);
      const uploadOperations = [{ method: "PUT", url: `https://${UPLOAD_HOST}/${shot.id}`, offset: 0, length: fileSize, requestHeaders: [{ name: "Content-Type", value: "image/png" }] }];
      return ok({ id: shot.id, attributes: { fileName, uploadOperations } });
    }
    if (method === "PATCH" && (m = path.match(/^\/v1\/appScreenshots\/(\w+)$/))) {
      const shot = allShots().flat().find((s) => s.id === m[1]);
      if (body.data.attributes.uploaded) Object.assign(shot, { checksum: body.data.attributes.sourceFileChecksum, state: state.uploadState });
      return ok(shotJson(shot));
    }
    if (method === "DELETE" && (m = path.match(/^\/v1\/appScreenshots\/(\w+)$/))) {
      for (const list of allShots()) {
        const i = list.findIndex((s) => s.id === m[1]);
        if (i >= 0) list.splice(i, 1);
      }
      return noContent;
    }
    if (method === "PATCH" && (m = path.match(/^\/v1\/appScreenshotSets\/set-([\w-]+?)-(APP_\w+)\/relationships\/appScreenshots$/))) {
      const shots = locOf(m[1]).shots;
      const order = body.data.map((x) => x.id);
      shots[m[2]] = order.map((id) => shots[m[2]].find((s) => s.id === id));
      return noContent;
    }
    if (method === "PATCH" && (m = path.match(/^\/v1\/appStoreVersionLocalizations\/loc-([\w-]+)$/))) {
      for (const list of Object.values(state.locs)) {
        const l = list.find((x) => x.locale === m[1]);
        if (l) Object.assign(l.attributes, body.data.attributes);
      }
      return ok({ id: `loc-${m[1]}` });
    }
    if (method === "GET" && path === `/v1/apps/${APP}/reviewSubmissions`) {
      return ok(state.submissions.filter((s) => s.attributes.platform === q.get("filter[platform]") && s.attributes.state === q.get("filter[state]")));
    }
    if (method === "POST" && path === "/v1/reviewSubmissions") {
      const s = { id: `rs${state.next++}`, attributes: { ...body.data.attributes, state: "READY_FOR_REVIEW" } };
      state.submissions.push(s);
      return ok(s);
    }
    if (method === "GET" && (m = path.match(/^\/v1\/reviewSubmissions\/(\w+)\/items$/))) {
      return ok((state.items[m[1]] ?? []).map((id) => ({ id: `i-${id}`, relationships: { appStoreVersion: { data: { id } } } })));
    }
    if (method === "POST" && path === "/v1/reviewSubmissionItems") {
      const sid = body.data.relationships.reviewSubmission.data.id;
      (state.items[sid] ??= []).push(body.data.relationships.appStoreVersion.data.id);
      return ok({ id: "item" });
    }
    if (method === "PATCH" && (m = path.match(/^\/v1\/reviewSubmissions\/(\w+)$/))) {
      const s = state.submissions.find((x) => x.id === m[1]);
      if (body.data.attributes.submitted) s.attributes.state = "WAITING_FOR_REVIEW";
      return ok(s);
    }
    return { status: 500, body: { errors: [{ code: "UNEXPECTED", title: `${method} ${path}` }] } };
  };
  const fetchImpl = async (url, init) => {
    const upload = new URL(url).host === UPLOAD_HOST;
    const body = init.body && !upload ? JSON.parse(init.body) : (init.body ?? null);
    const res = route(init.method, url, body);
    state.calls.push(`${init.method} ${new URL(url).pathname}`);
    return { ok: res.status < 400, status: res.status, text: async () => (res.body === undefined ? "" : JSON.stringify(res.body)) };
  };
  return { state, client: createClient({ fetchImpl, getToken: () => "token" }) };
}

const ver = (id, platform, versionString, appStoreState) => ({ id, attributes: { platform, versionString, appStoreState } });
const build = (id, platform, preRelease, number, processingState, uploadedDate = "2026-11-28T10:00:00Z") => ({
  id,
  platform,
  preRelease,
  attributes: { version: number, processingState, uploadedDate, expired: false },
});
const goodLoc = (types) => {
  const shots = Object.fromEntries(types.map((t) => [t, 3]));
  return { locale: "en-US", attributes: { description: "d", keywords: "k", supportUrl: "https://x.test" }, shots, screenshots: shots };
};
const detail = { contactFirstName: "A", contactEmail: SECRET, demoAccountPassword: SECRET, notes: SECRET, demoAccountRequired: true };
const wrote = (state) => state.calls.filter((c) => !c.startsWith("GET"));
const deps = () => {
  const lines = [];
  const sleeps = [];
  return { lines, sleeps, log: (l) => lines.push(l), sleep: async (ms) => sleeps.push(ms), screenshotSets: [] };
};
const opts = (over) => ({ appId: APP, platform: "MAC_OS", version: "1.2.2", build: "6.4", waitMinutes: 90, submit: true, ...over });

test("decideVersion: a live or processing version of the target is done", () => {
  for (const state of ["READY_FOR_SALE", "PENDING_DEVELOPER_RELEASE", "PROCESSING_FOR_APP_STORE"]) {
    const d = decideVersion([{ id: "a", versionString: "1.2.2", state }], "1.2.2");
    assert.equal(d.action, "done", state);
  }
});

test("decideVersion: a version in review makes the platform skip", () => {
  for (const state of ["WAITING_FOR_REVIEW", "IN_REVIEW", "PENDING_APPLE_RELEASE", "ACCEPTED"]) {
    const d = decideVersion([{ id: "a", versionString: "1.0", state }], "1.2.2");
    assert.equal(d.action, "skip", state);
    assert.match(d.reason, /1\.0 is /);
  }
});

test("decideVersion: an editable version is renamed or used, else a new one is created", () => {
  for (const state of ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY"]) {
    assert.equal(decideVersion([{ id: "a", versionString: "1.0", state }], "1.2.2").action, "rename", state);
  }
  assert.equal(decideVersion([{ id: "a", versionString: "1.2.2", state: "PREPARE_FOR_SUBMISSION" }], "1.2.2").action, "use");
  assert.equal(decideVersion([{ id: "a", versionString: "1.0", state: "READY_FOR_SALE" }], "1.2.2").action, "create");
  assert.equal(decideVersion([], "1.2.2").action, "create");
});

test("pickBuild: valid, failed, processing, none, and a chosen number", () => {
  const b = (number, state, uploaded) => ({ id: `b${number}`, number, state, uploaded });
  assert.equal(pickBuild([b("6.3", "VALID", "1"), b("6.4", "VALID", "2")], null).build.number, "6.4");
  assert.equal(pickBuild([b("6.3", "VALID", "1"), b("6.4", "PROCESSING", "2")], null).status, "processing");
  assert.equal(pickBuild([b("6.4", "INVALID", "2")], "6.4").status, "failed");
  assert.equal(pickBuild([b("6.4", "FAILED", "2")], null).status, "failed");
  assert.equal(pickBuild([b("6.3", "VALID", "1")], "6.4").status, "none");
  assert.equal(pickBuild([], null).status, "none");
  assert.equal(pickBuild([b("6.3", "VALID", "1"), b("6.4", "PROCESSING", "2")], "6.3").status, "valid");
});

test("checkComplete needs text and the screenshots of the platform", () => {
  assert.deepEqual(checkComplete("MAC_OS", [goodLoc(["APP_DESKTOP"])]), []);
  assert.deepEqual(checkComplete("IOS", [goodLoc(["APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129"])]), []);
  assert.match(checkComplete("IOS", [goodLoc(["APP_IPHONE_67"])]).join(), /APP_IPAD_PRO_3GEN_129/);
  assert.match(checkComplete("MAC_OS", [{ ...goodLoc([]), attributes: { description: "d" } }]).join(), /keywords.*supportUrl.*APP_DESKTOP/);
  assert.ok(checkComplete("MAC_OS", []).length);
});

test("reviewDetailAttributes keeps the filled fields only", () => {
  assert.deepEqual(reviewDetailAttributes({ attributes: { contactFirstName: "A", notes: "", demoAccountName: null, other: "x", demoAccountRequired: false } }), {
    contactFirstName: "A",
    demoAccountRequired: false,
  });
});

test("openSubmission and autoSubmitOff", () => {
  assert.equal(openSubmission([{ id: "1", state: "COMPLETE" }, { id: "2", state: "READY_FOR_REVIEW" }]).id, "2");
  assert.equal(openSubmission([]), null);
  assert.equal(autoSubmitOff("false"), true);
  assert.equal(autoSubmitOff("FALSE"), true);
  assert.equal(autoSubmitOff("true"), false);
  assert.equal(autoSubmitOff(undefined), false);
});

test("a version that is already live is done with no write", async () => {
  const { state, client } = fakeAsc({ versions: [ver("m1", "MAC_OS", "1.2.2", "READY_FOR_SALE")] });
  const d = deps();
  const r = await runSubmit(client, opts(), d);
  assert.equal(r.status, "done");
  assert.deepEqual(wrote(state), []);
});

test("a version in review is skipped with exit 0 and no write (iOS 1.0 case)", async () => {
  const { state, client } = fakeAsc({ versions: [ver("i1", "IOS", "1.0", "WAITING_FOR_REVIEW")] });
  const d = deps();
  const r = await runSubmit(client, opts({ platform: "IOS" }), d);
  assert.equal(r.status, "skipped");
  assert.match(r.detail, /1\.0 is waiting for review/);
  assert.deepEqual(wrote(state), []);
  assert.match(d.lines.join("\n"), /skipped/);
});

test("an editable version is renamed, gets the build and the review details, and is submitted", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("i1", "IOS", "1.0", "WAITING_FOR_REVIEW"), ver("m1", "MAC_OS", "1.0", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { i1: detail },
    locs: { default: [goodLoc(["APP_DESKTOP"])] },
  });
  state.currentVersion = "default";
  const d = deps();
  const r = await runSubmit(client, opts(), d);
  assert.equal(r.status, "submitted");
  const mac = state.versions.find((v) => v.id === "m1");
  assert.equal(mac.attributes.versionString, "1.2.2");
  assert.equal(mac.attributes.releaseType, "AFTER_APPROVAL");
  assert.equal(mac.build, "b1");
  assert.deepEqual(state.details.m1, reviewDetailAttributes({ attributes: detail }));
  assert.equal(state.submissions.length, 1);
  assert.equal(state.submissions[0].attributes.platform, "MAC_OS");
  assert.equal(state.submissions[0].attributes.state, "WAITING_FOR_REVIEW");
  assert.deepEqual(state.items[state.submissions[0].id], ["m1"]);
  assert.equal(state.versions.find((v) => v.id === "i1").attributes.appStoreState, "WAITING_FOR_REVIEW");
});

test("the log never shows review detail values", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("i1", "IOS", "1.0", "READY_FOR_SALE"), ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { i1: detail },
    locs: { default: [goodLoc(["APP_DESKTOP"])] },
  });
  state.currentVersion = "default";
  const d = deps();
  await runSubmit(client, opts(), d);
  assert.ok(!d.lines.join("\n").includes(SECRET));
  assert.match(d.lines.join("\n"), /review details copied/);
});

test("with no version for the platform, a new one is created", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("i1", "IOS", "1.0", "READY_FOR_SALE")],
    builds: [build("b1", "IOS", "1.2.2", "6.4", "VALID")],
    details: { i1: detail },
    locs: { default: [goodLoc(["APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129"])] },
  });
  state.currentVersion = "default";
  const r = await runSubmit(client, opts({ platform: "IOS" }), deps());
  assert.equal(r.status, "submitted");
  const created = state.versions.find((v) => v.id !== "i1");
  assert.equal(created.attributes.versionString, "1.2.2");
  assert.equal(created.attributes.platform, "IOS");
  assert.equal(created.build, "b1");
  assert.ok(state.calls.includes("POST /v1/appStoreVersions"));
});

test("an INVALID build stops the run", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.0", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "INVALID")],
  });
  await assert.rejects(runSubmit(client, opts(), deps()), /6\.4 is INVALID/);
  assert.deepEqual(wrote(state), []);
});

test("a build that stays in processing times out after the wait", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.0", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "PROCESSING")],
  });
  const d = deps();
  await assert.rejects(runSubmit(client, opts({ waitMinutes: 3 }), d), /no valid build for 1\.2\.2 after 3 minutes/);
  assert.equal(d.sleeps.length, 3);
  assert.ok(d.sleeps.every((ms) => ms === 60_000));
  assert.deepEqual(wrote(state), []);
});

test("a build that becomes VALID while the script waits is used", async () => {
  let polls = 0;
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "PROCESSING")],
    details: { m1: detail },
    locs: { default: [goodLoc(["APP_DESKTOP"])] },
    onBuildPoll: (s) => {
      if (++polls === 3) s.builds[0].attributes.processingState = "VALID";
    },
  });
  state.currentVersion = "default";
  const d = deps();
  const r = await runSubmit(client, opts(), d);
  assert.equal(r.status, "submitted");
  assert.equal(d.sleeps.length, 2);
});

test("with no build and a wait of 0, a pending run skips and changes nothing", async () => {
  const { state, client } = fakeAsc({ versions: [ver("i1", "IOS", "1.0", "READY_FOR_SALE")] });
  const r = await runSubmit(client, opts({ platform: "IOS", build: null, waitMinutes: 0, skipIfNoBuild: true }), deps());
  assert.equal(r.status, "no-build");
  assert.deepEqual(wrote(state), []);
});

test("a pending run uses the newest valid build with no build number", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.3", "VALID", "2026-11-28T08:00:00Z"), build("b2", "MAC_OS", "1.2.2", "6.4", "VALID", "2026-11-28T09:00:00Z")],
    details: { m1: detail },
    locs: { default: [goodLoc(["APP_DESKTOP"])] },
  });
  state.currentVersion = "default";
  const r = await runSubmit(client, opts({ build: null, waitMinutes: 0, skipIfNoBuild: true }), deps());
  assert.equal(r.status, "submitted");
  assert.equal(state.versions[0].build, "b2");
});

test("a macOS version with no review details and no iOS source stops the run", async () => {
  const { client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    locs: { default: [goodLoc(["APP_DESKTOP"])] },
  });
  await assert.rejects(runSubmit(client, opts(), deps()), /no review details to copy/);
});

test("an incomplete listing stops the run before the submission", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { m1: detail },
    locs: { default: [goodLoc([])] },
  });
  state.currentVersion = "default";
  await assert.rejects(runSubmit(client, opts(), deps()), /not complete.*APP_DESKTOP/);
  assert.ok(!state.calls.some((c) => c.includes("reviewSubmission")));
});

test("submit false attaches the build and sends nothing to App Review", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { m1: detail },
    locs: { default: [goodLoc(["APP_DESKTOP"])] },
  });
  state.currentVersion = "default";
  const r = await runSubmit(client, opts({ submit: !autoSubmitOff("false") }), deps());
  assert.equal(r.status, "ready");
  assert.equal(state.versions[0].build, "b1");
  assert.ok(!state.calls.some((c) => c.includes("reviewSubmission")));
});

test("an open review submission is reused and an item is not added twice", async () => {
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { m1: detail },
    locs: { default: [goodLoc(["APP_DESKTOP"])] },
    submissions: [{ id: "rs1", attributes: { platform: "MAC_OS", state: "READY_FOR_REVIEW" } }],
    items: { rs1: ["m1"] },
  });
  state.currentVersion = "default";
  await runSubmit(client, opts(), deps());
  assert.equal(state.submissions.length, 1);
  assert.ok(!state.calls.includes("POST /v1/reviewSubmissionItems"));
  assert.equal(state.submissions[0].attributes.state, "WAITING_FOR_REVIEW");
});

test("plan tells what each platform needs", async () => {
  const { client } = fakeAsc({
    versions: [ver("i1", "IOS", "1.0", "WAITING_FOR_REVIEW"), ver("m1", "MAC_OS", "1.0", "PREPARE_FOR_SUBMISSION")],
  });
  assert.equal(await describePlan(client, APP, "IOS", "1.2.2"), "IOS: skip, 1.0 is waiting for review");
  assert.equal(await describePlan(client, APP, "MAC_OS", "1.2.2"), "MAC_OS: rename 1.0 → 1.2.2, wait for build, then submit");
});

test("isUpdate is true only when another version was released", () => {
  const v = (id, state) => ({ id, versionString: "1", state });
  assert.equal(isUpdate([v("a", "PREPARE_FOR_SUBMISSION")], "a"), false);
  assert.equal(isUpdate([v("a", "PREPARE_FOR_SUBMISSION"), v("b", "WAITING_FOR_REVIEW")], "a"), false);
  assert.equal(isUpdate([v("a", "PREPARE_FOR_SUBMISSION"), v("b", "READY_FOR_SALE")], "a"), true);
  assert.equal(isUpdate([v("a", "PREPARE_FOR_SUBMISSION"), v("b", "REPLACED_WITH_NEW_VERSION")], "a"), true);
  assert.equal(isUpdate([v("a", "READY_FOR_SALE")], "a"), false);
});

test("whatsNewPatches replaces a copied text, skips a current one, trims, and rejects a long text", () => {
  const locs = [
    { id: "1", locale: "en-US", attributes: { whatsNew: "" } },
    { id: "2", locale: "id", attributes: { whatsNew: "Fixes." } },
    { id: "3", locale: "de-DE", attributes: { whatsNew: "Notes of the previous version" } },
  ];
  assert.deepEqual(whatsNewPatches(locs, () => "  Fixes.\n"), [
    { id: "1", locale: "en-US", whatsNew: "Fixes." },
    { id: "3", locale: "de-DE", whatsNew: "Fixes." },
  ]);
  assert.throws(() => whatsNewPatches(locs, () => "x".repeat(4001)), /en-US.*4000/);
});

const iosLoc = (whatsNew) => ({ ...goodLoc(["APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129"]), attributes: { description: "d", keywords: "k", supportUrl: "https://x.test", ...(whatsNew === undefined ? {} : { whatsNew }) } });
const iosSeed = (released, locs) => ({
  versions: [...(released ? [ver("i0", "IOS", "1.0", "READY_FOR_SALE")] : []), ver("i1", "IOS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
  builds: [build("b1", "IOS", "1.2.2", "6.4", "VALID")],
  details: { i1: detail },
  locs: { default: locs },
});
const iosOpts = () => opts({ platform: "IOS" });
const patchCalls = (state) => state.calls.filter((c) => c.startsWith("PATCH /v1/appStoreVersionLocalizations"));

test("a first version gets no What's New and is submitted", async () => {
  const { state, client } = fakeAsc(iosSeed(false, [iosLoc()]));
  state.currentVersion = "default";
  const r = await runSubmit(client, iosOpts(), { ...deps(), readNotes: () => assert.fail("must not read notes") });
  assert.equal(r.status, "submitted");
  assert.deepEqual(patchCalls(state), []);
});

test("an update with an empty What's New gets the release notes, then is submitted", async () => {
  const { state, client } = fakeAsc(iosSeed(true, [iosLoc(""), { ...iosLoc(undefined), locale: "id" }]));
  state.currentVersion = "default";
  const d = deps();
  const r = await runSubmit(client, iosOpts(), { ...d, readNotes: (l) => `notes ${l}\n` });
  assert.equal(r.status, "submitted");
  assert.deepEqual(patchCalls(state), ["PATCH /v1/appStoreVersionLocalizations/loc-en-US", "PATCH /v1/appStoreVersionLocalizations/loc-id"]);
  assert.equal(state.locs.default[0].attributes.whatsNew, "notes en-US");
  assert.match(d.lines.join("\n"), /IOS: what's new set for en-US/);
  assert.ok(state.calls.some((c) => c.includes("reviewSubmission")));
});

test("an update keeps a What's New that already equals the release notes", async () => {
  const { state, client } = fakeAsc(iosSeed(true, [iosLoc("Kept")]));
  state.currentVersion = "default";
  const r = await runSubmit(client, iosOpts(), { ...deps(), readNotes: () => "Kept\n" });
  assert.equal(r.status, "submitted");
  assert.deepEqual(patchCalls(state), []);
  assert.equal(state.locs.default[0].attributes.whatsNew, "Kept");
});

test("an update replaces the What's New that App Store Connect copied from the previous version", async () => {
  const { state, client } = fakeAsc(iosSeed(true, [iosLoc("Notes of 1.4.1")]));
  state.currentVersion = "default";
  const d = deps();
  const r = await runSubmit(client, iosOpts(), { ...d, readNotes: () => "Notes of 1.5.0\n" });
  assert.equal(r.status, "submitted");
  assert.deepEqual(patchCalls(state), ["PATCH /v1/appStoreVersionLocalizations/loc-en-US"]);
  assert.equal(state.locs.default[0].attributes.whatsNew, "Notes of 1.5.0");
  assert.match(d.lines.join("\n"), /IOS: what's new set for en-US/);
});

test("an update with a locale that has no release notes stops before the submission", async () => {
  const { state, client } = fakeAsc(iosSeed(true, [iosLoc(""), { ...iosLoc(""), locale: "id" }]));
  state.currentVersion = "default";
  const readNotes = (l) => {
    if (l === "id") throw new Error("ENOENT");
    return "notes";
  };
  await assert.rejects(runSubmit(client, iosOpts(), { ...deps(), readNotes }), /No release notes for id/);
  assert.ok(!state.calls.some((c) => c.includes("reviewSubmission")));
});

test("checkComplete reports a missing whatsNew only for an update", () => {
  const locs = [{ locale: "en-US", attributes: { description: "d", keywords: "k", supportUrl: "u" }, screenshots: { APP_DESKTOP: 1 } }];
  assert.deepEqual(checkComplete("MAC_OS", locs), []);
  assert.deepEqual(checkComplete("MAC_OS", locs, { update: true }), ["en-US has no whatsNew"]);
});

test("nextBuild numbers a build after the highest one", () => {
  assert.equal(nextBuild([], 6), "6.1");
  assert.equal(nextBuild(["6.2", "6.6", "6.5"], 6), "6.7");
  assert.equal(nextBuild(["6.6"], 7), "7.1");
  assert.equal(nextBuild(["6.10", "6.9"], 6), "6.11");
  assert.equal(nextBuild(["8.3"], 6), "8.4");
  assert.equal(nextBuild(["6.6.2"], 6), "6.7");
  assert.equal(nextBuild(["abc", "6.1"], 6), "6.2");
  assert.equal(nextBuild(["7"], 6), "7.1");
  assert.equal(nextBuild(["abc"], 6), "6.1");
});

const shotRoot = mkdtempSync(join(tmpdir(), "asc-release-test-"));
after(() => rmSync(shotRoot, { recursive: true, force: true }));

// Writes small stand-in PNG files and returns an entry in the shape of repoScreenshotSets.
function repoSet(locale, folder, displayType, names) {
  const dir = join(shotRoot, locale, folder);
  mkdirSync(dir, { recursive: true });
  const files = names.map((name) => {
    const file = join(dir, name);
    writeFileSync(file, `png ${locale} ${folder} ${name}`);
    return file;
  });
  return { locale, folder, displayType, files };
}
const sums = (entry) => entry.files.map((f) => md5(readFileSync(f)));
const listing = { description: "d", keywords: "k", supportUrl: "https://x.test", whatsNew: "Fixes." };
const shotWrites = (state) => state.calls.filter((c) => /^(POST|PATCH|DELETE|PUT) \/(v1\/appScreenshot|s\d+$)/.test(c));
const submitAt = (state) => state.calls.indexOf("POST /v1/reviewSubmissions");

test("sameScreenshots needs the same checksums in the same order, and finished uploads", () => {
  const s = (sourceFileChecksum, st = "COMPLETE") => ({ attributes: { sourceFileChecksum, assetDeliveryState: { state: st } } });
  assert.equal(sameScreenshots([s("aa"), s("bb")], ["aa", "bb"]), true);
  assert.equal(sameScreenshots([s("AA"), s("bb", "UPLOAD_COMPLETE")], ["aa", "bb"]), true);
  assert.equal(sameScreenshots([s("bb"), s("aa")], ["aa", "bb"]), false);
  assert.equal(sameScreenshots([s("aa")], ["aa", "bb"]), false);
  assert.equal(sameScreenshots([s("aa"), s("bb"), s("cc")], ["aa", "bb"]), false);
  assert.equal(sameScreenshots([s("aa"), s("bb", "FAILED")], ["aa", "bb"]), false);
  assert.equal(sameScreenshots([s("aa"), s("bb", "AWAITING_UPLOAD")], ["aa", "bb"]), false);
  assert.equal(sameScreenshots([s(null)], ["aa"]), false);
});

test("a new version gets the repo screenshots before it is sent to App Review", async () => {
  const mac = repoSet("en-US", "mac", "APP_DESKTOP", ["01-home.png", "02-approval.png", "03-glance.png", "04-live.png"]);
  const { state, client } = fakeAsc({
    versions: [ver("i1", "IOS", "1.4.1", "READY_FOR_SALE"), ver("m0", "MAC_OS", "1.2.2", "READY_FOR_SALE")],
    builds: [build("b1", "MAC_OS", "1.2.3", "6.12", "VALID")],
    details: { i1: detail },
    locs: { default: [{ locale: "en-US", attributes: listing, shots: { APP_DESKTOP: 5 } }] },
  });
  state.currentVersion = "default";
  const old = state.locs.default[0].shots.APP_DESKTOP.map((s) => s.id);
  const d = deps();
  const r = await runSubmit(client, opts({ version: "1.2.3", build: "6.12" }), { ...d, screenshotSets: [mac] });

  assert.equal(r.status, "submitted");
  assert.ok(state.calls.includes("POST /v1/appStoreVersions"));
  const now = state.locs.default[0].shots.APP_DESKTOP;
  assert.deepEqual(now.map((s) => s.fileName), ["01-home.png", "02-approval.png", "03-glance.png", "04-live.png"]);
  assert.deepEqual(now.map((s) => s.checksum), sums(mac));
  assert.deepEqual(now.map((s) => s.uploadedMd5), sums(mac));
  for (const id of old) assert.ok(state.calls.includes(`DELETE /v1/appScreenshots/${id}`), id);
  const lastShotWrite = state.calls.lastIndexOf(shotWrites(state).at(-1));
  assert.ok(lastShotWrite >= 0 && lastShotWrite < submitAt(state), "screenshots before the submission");
  assert.match(d.lines.join("\n"), /MAC_OS: en-US mac: 4 screenshot\(s\) uploaded/);
  assert.equal(r.detail, "build 6.12 sent to App Review; screenshots: en-US mac uploaded (4)");
});

test("a set that already has the repo checksums is not uploaded again", async () => {
  const iphone = repoSet("en-US", "iphone-6.9", "APP_IPHONE_67", ["01.png", "02.png", "03.png"]);
  const ipad = repoSet("en-US", "ipad-13", "APP_IPAD_PRO_3GEN_129", ["01.png", "02.png", "03.png"]);
  const { state, client } = fakeAsc({
    ...iosSeed(true, []),
    locs: {
      default: [
        {
          locale: "en-US",
          attributes: listing,
          shots: { APP_IPHONE_67: sums(iphone).map((checksum) => ({ checksum, state: "COMPLETE" })), APP_IPAD_PRO_3GEN_129: 3 },
        },
      ],
    },
  });
  state.currentVersion = "default";
  const iphoneIds = state.locs.default[0].shots.APP_IPHONE_67.map((s) => s.id);
  const d = deps();
  const r = await runSubmit(client, iosOpts(), { ...d, screenshotSets: [iphone, ipad] });

  assert.equal(r.status, "submitted");
  assert.deepEqual(state.locs.default[0].shots.APP_IPHONE_67.map((s) => s.id), iphoneIds);
  assert.ok(!state.calls.some((c) => iphoneIds.some((id) => c.endsWith(`/${id}`))));
  assert.equal(state.calls.filter((c) => c === "POST /v1/appScreenshots").length, 3);
  assert.deepEqual(state.locs.default[0].shots.APP_IPAD_PRO_3GEN_129.map((s) => s.checksum), sums(ipad));
  const log = d.lines.join("\n");
  assert.match(log, /IOS: en-US iphone-6\.9: 3 screenshot\(s\) already match the repo/);
  assert.match(log, /IOS: en-US ipad-13: 3 screenshot\(s\) uploaded/);
  assert.match(r.detail, /screenshots: en-US iphone-6\.9 unchanged \(3\), en-US ipad-13 uploaded \(3\)$/);
});

test("when every set matches the repo, the release writes no screenshot", async () => {
  const mac = repoSet("en-US", "mac", "APP_DESKTOP", ["01.png", "02.png", "03.png"]);
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { m1: detail },
    locs: { default: [{ locale: "en-US", attributes: listing, shots: { APP_DESKTOP: sums(mac).map((checksum) => ({ checksum, state: "COMPLETE" })) } }] },
  });
  state.currentVersion = "default";
  const r = await runSubmit(client, opts(), { ...deps(), screenshotSets: [mac] });
  assert.equal(r.status, "submitted");
  assert.deepEqual(shotWrites(state), []);
});

test("a repo locale with no localization on the version is skipped", async () => {
  const en = repoSet("en-US", "mac", "APP_DESKTOP", ["01.png", "02.png", "03.png"]);
  const id = repoSet("id", "mac", "APP_DESKTOP", ["01.png", "02.png", "03.png"]);
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { m1: detail },
    locs: { default: [{ locale: "en-US", attributes: listing, shots: {} }] },
  });
  state.currentVersion = "default";
  const d = deps();
  const r = await runSubmit(client, opts(), { ...d, screenshotSets: [en, id] });
  assert.equal(r.status, "submitted");
  assert.ok(state.calls.includes("POST /v1/appScreenshotSets"));
  assert.deepEqual(state.locs.default[0].shots.APP_DESKTOP.map((s) => s.checksum), sums(en));
  assert.match(d.lines.join("\n"), /MAC_OS: id mac: skipped, the version has no id localization/);
  assert.match(r.detail, /en-US mac uploaded \(3\), id mac skipped$/);
});

test("a failed screenshot upload stops the run before the submission", async () => {
  const mac = repoSet("en-US", "mac", "APP_DESKTOP", ["01.png", "02.png", "03.png"]);
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { m1: detail },
    locs: { default: [{ locale: "en-US", attributes: listing, shots: { APP_DESKTOP: 3 } }] },
    uploadState: "FAILED",
  });
  state.currentVersion = "default";
  await assert.rejects(runSubmit(client, opts(), { ...deps(), screenshotSets: [mac] }), /en-US mac: an upload FAILED/);
  assert.ok(!state.calls.some((c) => c.includes("reviewSubmission")));
});

test("screenshots that stay unprocessed stop the run before the submission", async () => {
  const mac = repoSet("en-US", "mac", "APP_DESKTOP", ["01.png", "02.png", "03.png"]);
  const { state, client } = fakeAsc({
    versions: [ver("m1", "MAC_OS", "1.2.2", "PREPARE_FOR_SUBMISSION")],
    builds: [build("b1", "MAC_OS", "1.2.2", "6.4", "VALID")],
    details: { m1: detail },
    locs: { default: [{ locale: "en-US", attributes: listing, shots: { APP_DESKTOP: 3 } }] },
    uploadState: "UPLOAD_COMPLETE",
  });
  state.currentVersion = "default";
  const d = deps();
  await assert.rejects(runSubmit(client, opts(), { ...d, screenshotSets: [mac] }), /en-US mac: the screenshots are not processed after 40 checks/);
  assert.equal(d.sleeps.length, 39);
  assert.ok(!state.calls.some((c) => c.includes("reviewSubmission")));
});
