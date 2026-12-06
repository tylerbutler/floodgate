import assert from "node:assert/strict";
import * as app from "./floodgate_admin.mjs";
import * as api from "./floodgate_admin/api.mjs";
import * as router from "./floodgate_admin/router.mjs";
import * as login from "./floodgate_admin/page/login.mjs";
import * as register from "./floodgate_admin/page/register.mjs";
import * as detail from "./floodgate_admin/page/tenant_detail.mjs";
import * as documents from "./floodgate_admin/page/document_list.mjs";
import * as document from "./floodgate_admin/page/document_detail.mjs";
import * as effect from "../lustre/lustre/effect.mjs";
import { to_string } from "../lustre/lustre/element.mjs";
import { Ok, Error } from "./gleam.mjs";
import { Some, None } from "../gleam_stdlib/gleam/option.mjs";

async function with_environment(check) {
  const keys = ["window", "document", "localStorage", "fetch", "navigator"];
  const originals = keys.map((key) => Object.getOwnPropertyDescriptor(globalThis, key));
  const requests = [];
  const completions = [];
  const history = [];
  const storage = new Map([["floodgate_admin:session_token", "test-token"]]);
  const location = { origin: "https://floodgate.example", pathname: "/admin/login", search: "", hash: "" };
  try {
    globalThis.window = {
      location,
      history: {
        state: { existing: "state" },
        pushState() {},
        replaceState(state, title, path) {
          history.push({ state, title, path });
          const url = new URL(path, location.origin);
          location.pathname = url.pathname;
          location.search = url.search;
          location.hash = url.hash;
        },
      },
      requestAnimationFrame() {},
      dispatchEvent() {},
      addEventListener() {},
    };
    globalThis.document = { title: "", addEventListener() {} };
    globalThis.localStorage = {
      getItem: (key) => storage.get(key) ?? null,
      setItem: (key, value) => storage.set(key, value),
      removeItem: (key) => storage.delete(key),
    };
    globalThis.fetch = (request) => {
      requests.push(request);
      return new Promise((resolve, reject) => completions.push({ resolve, reject }));
    };
    const respond = async (index, status, body) => {
      assert.ok(completions[index], `Missing request ${index}: ${requests.map((r) => r.url)}`);
      completions[index].resolve(new Response(JSON.stringify(body), { status }));
      await new Promise(setImmediate);
    };
    const fail = async (index) => {
      completions[index].reject(new TypeError("offline"));
      await new Promise(setImmediate);
    };
    await check({ requests, location, storage, history, respond, fail });
  } finally {
    keys.forEach((key, index) => {
      if (originals[index]) Object.defineProperty(globalThis, key, originals[index]);
      else delete globalThis[key];
    });
  }
}

function perform(pending, dispatch = () => {}) {
  const ignore = () => {};
  effect.perform(pending, dispatch, ignore, ignore, ignore, ignore);
}

function step(model, message) {
  const [updated, pending] = app.update(model, message);
  perform(pending);
  return updated;
}

export async function inspector_checks() {
  await with_environment(({ requests, location }) => {
    for (const route of [
      new router.DocumentList("tenant"),
      new router.DocumentDetail("tenant", "doc"),
    ]) {
      location.pathname = router.to_path(route);
      let [model, initial] = app.init();
      assert.deepEqual(model.route, route);
      perform(initial);
      assert.deepEqual(requests.map((request) => request.url).sort(), [
        "https://floodgate.example/api/auth/config",
        "https://floodgate.example/api/auth/me",
      ]);
      requests.length = 0;
      assert.match(to_string(app.view(model)), /Document inspector unavailable/);
      model = step(model, new app.OnRouteChange(new router.Login()));
      model = step(model, new app.OnRouteChange(route));
      model = step(model, session_response(model, new app.MeResponse(new Ok(new api.User("id", "email", "Admin", 0)))));
      model = step(model, new app.DocumentListMessage(new documents.Retry()));
      for (const message of [
        new document.LoadMoreDeltas(),
        new document.ViewBlob("sha"),
        new document.ViewTree("sha"),
        new document.ViewCommit("sha"),
      ]) {
        model = step(model, new app.DocumentDetailMessage(message));
      }
      assert.deepEqual(requests, []);
      model = step(model, new app.OnRouteChange(new router.TenantDetail("tenant")));
      assert.deepEqual(requests.map((request) => request.url), [
        "https://floodgate.example/api/tenants/tenant",
      ]);
      model = step(model, page_response(model, new app.GetTenantResponse(new Ok(new api.TenantWithSecrets("tenant", "Tenant", "one", "two")))));
      const html = to_string(app.view(model));
      assert.match(html, /Inspector unavailable/);
      assert.doesNotMatch(html, /href="[^"]*\/documents/);
      requests.length = 0;
      step(model, new app.OnRouteChange(new router.Tenants()));
      assert.equal(requests[0].url, "https://floodgate.example/api/tenants");
      requests.length = 0;
    }
  });
  await with_environment(({ requests, location, storage }) => {
    storage.clear();
    location.pathname = "/admin/tenants/tenant/documents/doc";
    let model = app.init()[0];
    assert.ok(model.route instanceof router.Login);
    model = step(model, session_response(model, new app.MeResponse(new Ok(new api.User("id", "email", "Admin", 0)))));
    assert.ok(model.route instanceof router.DocumentDetail);
    assert.match(to_string(app.view(model)), /Document inspector unavailable/);
    assert.deepEqual(requests, []);
  });
}

export async function password_checks() {
  await with_environment(({ requests }) => {
    let model = app.init()[0];
    assert.equal(model.password_authentication, false);
    for (const error of [new api.NetworkError("offline"), new api.ServerError(500, ""), new api.DecodeError("bad")]) {
      model = step(model, new app.AuthenticationConfigResponse(new Error(error)));
      const html = to_string(app.view(model));
      assert.doesNotMatch(html, /<form|href="\/admin\/register"/);
      assert.match(html, /Couldn&#39;t check authentication options/);
      assert.match(html, /Sign in with GitHub/);
      step(model, new app.LoginMessage(new login.Submit()));
      step(model, new app.RegisterMessage(new register.Submit()));
      assert.deepEqual(requests, []);
    }
    model = step(model, new app.OnRouteChange(new router.Register()));
    assert.ok(model.route instanceof router.Login);
    model = step(model, new app.AuthenticationConfigResponse(new Ok(new api.AuthenticationConfig(false))));
    assert.doesNotMatch(to_string(app.view(model)), /<form/);
    model = step(model, new app.AuthenticationConfigResponse(new Ok(new api.AuthenticationConfig(true))));
    assert.match(to_string(app.view(model)), /<form/);
    step(model, new app.LoginMessage(new login.Submit()));
    assert.equal(requests.pop().url, "https://floodgate.example/api/auth/login");
    model = step(model, new app.OnRouteChange(new router.Register()));
    assert.match(to_string(app.view(model)), /<form/);
    step(model, new app.RegisterMessage(new register.Submit()));
    assert.equal(requests.pop().url, "https://floodgate.example/api/auth/register");
    model = step(model, new app.AuthenticationConfigResponse(new Error(new api.NetworkError("offline"))));
    assert.equal(model.password_authentication, false);
    assert.ok(model.route instanceof router.Login);
    step(model, new app.LoginMessage(new login.GithubLogin()));
    assert.equal(window.location.href, "/auth/github");
  });
}

export async function url_checks() {
  await with_environment(({ requests, location }) => {
    const tenant = "tenant /?#%2F";
    const doc = "doc /?#%25";
    const sha = "sha /?#%2F";
    const base = `${location.origin}/api/tenants/tenant%20%2F%3F%23%252F`;
    const docPath = `${base}/documents/doc%20%2F%3F%23%2525`;
    const shaPath = "sha%20%2F%3F%23%252F";
    const ignore = () => {};
    for (const [pending, expected] of [
      [api.get_tenant("token", tenant, ignore), base],
      [api.delete_tenant("token", tenant, ignore), base],
      [api.regenerate_secret("token", tenant, new api.Primary(), ignore), `${base}/secrets/1`],
      [api.list_documents("token", tenant, ignore), `${base}/documents`],
      [api.get_document("token", tenant, doc, ignore), docPath],
      [api.get_document_deltas("token", tenant, doc, -1, 100, ignore), `${docPath}/deltas?from=-1&limit=100`],
      [api.get_document_summaries("token", tenant, doc, ignore), `${docPath}/summaries`],
      [api.get_document_references("token", tenant, ignore), `${base}/refs`],
      [api.get_admin_blob("token", tenant, sha, ignore), `${base}/git/blobs/${shaPath}`],
      [api.get_admin_tree("token", tenant, sha, true, ignore), `${base}/git/trees/${shaPath}?recursive=1`],
      [api.get_admin_commit("token", tenant, sha, ignore), `${base}/git/commits/${shaPath}`],
    ]) {
      perform(pending);
      assert.equal(requests.pop().url, expected);
    }
    for (const origin of ["http://localhost:3000", "https://floodgate.example"]) {
      location.origin = origin;
      const tenantId = 'tenant "/?#%2F';
      const model = detail.set_loaded(detail.init(tenantId), "Tenant", "one", "two");
      const html = to_string(detail.view(model));
      assert.match(html, /Socket.IO base URL/);
      assert.ok(html.includes(`${origin}/api/tenants/tenant%20%22%2F%3F%23%252F/token-mint`));
      const snippet = html.match(/<pre[^>]*><code>([\s\S]*?)<\/code><\/pre>/)[1]
        .replaceAll("&quot;", '"').replaceAll("&#39;", "'")
        .replaceAll("&lt;", "<").replaceAll("&gt;", ">").replaceAll("&amp;", "&");
      let configuration;
      const FloodgateClient = function (options) { configuration = options; };
      new Function("FloodgateClient", "tokenProvider", "user", snippet.replace(/^import[^\n]+\n/, ""))(FloodgateClient, {}, {});
      assert.equal(configuration.connection.httpUrl, origin);
      assert.equal(configuration.connection.socketUrl, origin);
      assert.equal(configuration.connection.tenantId, tenantId);
    }
  });
}

function session_response(model, response) {
  return new app.ApiResponse(new app.SessionRequest(model.authentication_revision), response);
}

function page_response(model, response) {
  return new app.ApiResponse(new app.PageRequest(model.session_revision, model.page_revision), response);
}

function running_app(initial = app.init()) {
  let [model, pending] = initial;
  const send = (message) => {
    const updated = app.update(model, message);
    model = updated[0];
    perform(updated[1], send);
  };
  perform(pending, send);
  return { get model() { return model; }, send };
}

const user_json = { id: "operator", email: "admin@example.test", display_name: "Operator", created_at: 0 };
const tenant_json = (id, name = id) => ({ tenant: { id, name, secret1: "one", secret2: "two" } });

export async function session_checks() {
  await with_environment(async ({ storage, location, requests, respond }) => {
    storage.clear();
    location.pathname = "/admin/tenants/tenant";
    const running = running_app();
    assert.equal(requests[1].headers.get("authorization"), null);
    await respond(1, 401, {});
    assert.ok(running.model.route instanceof router.Login);
    assert.doesNotMatch(to_string(app.view(running.model)), /session expired/);
    assert.deepEqual(running.model.return_to, new Some(new router.TenantDetail("tenant")));
  });
  await with_environment(async ({ storage, respond }) => {
    storage.clear();
    const running = running_app();
    running.send(new app.OnRouteChange(new router.TenantDetail("cookie-tenant")));
    await respond(1, 200, { user: user_json });
    assert.deepEqual(running.model.route, new router.TenantDetail("cookie-tenant"));
    await respond(2, 401, {});
    assert.ok(running.model.route instanceof router.Login);
    assert.match(to_string(app.view(running.model)), /Your session expired/);
    assert.ok(running.model.session_token instanceof None);
  });
  await with_environment(async ({ location, storage, history, requests, respond }) => {
    location.pathname = "/admin/tenants/tenant";
    location.search = "?keep=one&token=secret%2Btoken&token=second&keep=two";
    location.hash = "#section";
    const running = running_app();
    assert.equal(storage.get("floodgate_admin:session_token"), "secret+token");
    assert.equal(requests[1].headers.get("authorization"), "Bearer secret+token");
    assert.deepEqual(history, [{
      state: { existing: "state" }, title: "",
      path: "/admin/tenants/tenant?keep=one&keep=two#section",
    }]);
    assert.doesNotMatch(location.search, /token/);
    await respond(1, 403, {});
    assert.match(to_string(app.view(running.model)), /Your session expired/);
    assert.equal(storage.has("floodgate_admin:session_token"), false);
  });
  await with_environment(async ({ location, storage, requests, respond, fail }) => {
    location.pathname = "/admin/tenants/tenant";
    const running = running_app();
    await respond(1, 200, { user: user_json });
    running.model.return_to = new Some(new router.TenantDetail("old"));
    running.send(new app.Logout());
    assert.equal(requests[3].url, "https://floodgate.example/api/auth/logout");
    await fail(3);
    assert.ok(running.model.route instanceof router.TenantDetail);
    assert.equal(storage.get("floodgate_admin:session_token"), "test-token");
    const html = to_string(app.view(running.model));
    assert.match(html, /Couldn&#39;t sign out/);
    assert.match(html, /alert-error app-flash" role="alert"/);
    await respond(2, 200, tenant_json("tenant"));
    assert.equal(running.model.tenant_detail.tenant_name, "tenant");
    running.send(new app.Logout());
    await respond(4, 200, { message: "Logged out" });
    assert.ok(running.model.route instanceof router.Login);
    assert.ok(running.model.return_to instanceof None);
    assert.ok(running.model.session_token instanceof None);
    assert.ok(running.model.user instanceof None);
    assert.equal(storage.has("floodgate_admin:session_token"), false);
    assert.equal(globalThis.document.title, "Sign in · Floodgate Admin");
  });
}

export async function navigation_race_checks() {
  await with_environment(async ({ respond }) => {
    const running = running_app();
    running.send(new app.OnRouteChange(new router.TenantDetail("A")));
    running.send(new app.OnRouteChange(new router.TenantDetail("B")));
    await respond(3, 200, tenant_json("B"));
    await respond(1, 200, { user: user_json });
    assert.deepEqual(running.model.route, new router.TenantDetail("B"));
    await respond(4, 200, tenant_json("B", "Current B"));
    await respond(2, 200, tenant_json("A"));
    assert.equal(running.model.tenant_detail.tenant_name, "Current B");
  });
  await with_environment(async ({ respond, storage }) => {
    const running = running_app([app.init()[0], effect.none()]);
    const visit = (id) => running.send(new app.OnRouteChange(new router.TenantDetail(id)));
    visit("A");
    const stale_scope = new app.PageRequest(running.model.session_revision, running.model.page_revision);
    visit("B");
    await respond(1, 200, tenant_json("B"));
    await respond(0, 200, tenant_json("A"));
    assert.equal(running.model.tenant_detail.tenant_id, "B");
    assert.equal(running.model.tenant_detail.tenant_name, "B", JSON.stringify(running.model.tenant_detail));
    visit("A");
    visit("B");
    visit("A");
    await respond(2, 404, {});
    assert.ok(running.model.tenant_detail.state instanceof detail.Loading);
    await respond(4, 200, tenant_json("A", "Newest A"));
    await respond(3, 401, {});
    assert.equal(running.model.tenant_detail.tenant_name, "Newest A");
    const current = running.model;
    const expired = new Error(new api.ServerError(401, "expired"));
    for (const response of [
      new app.TenantsResponse(expired), new app.DashboardTenantsResponse(expired),
      new app.CreateTenantResponse(expired), new app.GetTenantResponse(expired),
      new app.RegenerateSecretResponse(new api.Primary(), expired),
      new app.DeleteTenantResponse(expired), new app.DocumentListResponse(expired),
      new app.DocumentDetailResponse(expired), new app.DocumentDeltasResponse(expired),
      new app.DocumentSummariesResponse(expired), new app.DocumentReferencesResponse(expired),
      new app.GitBlobResponse(expired), new app.GitTreeResponse(expired), new app.GitCommitResponse(expired),
    ]) {
      running.send(new app.ApiResponse(stale_scope, response));
      assert.deepEqual(running.model, current);
    }
    assert.equal(storage.get("floodgate_admin:session_token"), "test-token");
    visit("missing");
    await respond(5, 404, {});
    assert.ok(running.model.tenant_detail.state instanceof detail.NotFound);
  });
}

export async function authentication_race_checks() {
  for (const submit of [
    new app.LoginMessage(new login.Submit()),
    new app.RegisterMessage(new register.Submit()),
  ]) {
    await with_environment(async ({ storage, respond }) => {
      const running = running_app();
      running.send(new app.AuthenticationConfigResponse(new Ok(new api.AuthenticationConfig(true))));
      running.send(new app.OnRouteChange(new router.TenantDetail("old-session")));
      running.send(submit);
      const pending_login = running.model;
      await respond(2, 401, {});
      assert.deepEqual(running.model, pending_login);
      assert.equal(storage.get("floodgate_admin:session_token"), "test-token");
      await respond(3, 200, { user: user_json, token: "new-token" });
      assert.equal(running.model.user[0].id, "operator");
      assert.equal(storage.get("floodgate_admin:session_token"), "new-token");
      assert.ok(running.model.route instanceof router.Dashboard);
    });
  }
  await with_environment(async ({ respond }) => {
    const running = running_app();
    running.send(new app.OnRouteChange(new router.TenantDetail("expired")));
    await respond(2, 401, {});
    await respond(1, 200, { user: user_json });
    assert.ok(running.model.route instanceof router.Login);
    assert.ok(running.model.user instanceof None);
  });
  for (const probe_status of [200, 401]) {
    await with_environment(async ({ storage, respond }) => {
      const running = running_app();
      running.send(new app.AuthenticationConfigResponse(new Ok(new api.AuthenticationConfig(true))));
      running.send(new app.LoginMessage(new login.Submit()));
      await respond(2, 200, { user: user_json, token: "same-token" });
      await respond(1, probe_status, { user: { ...user_json, id: "old-user" } });
      assert.equal(running.model.user[0].id, "operator");
      assert.equal(storage.get("floodgate_admin:session_token"), "same-token");
      running.send(new app.Logout());
      running.send(new app.LoginMessage(new login.Submit()));
      await respond(5, 200, { user: { ...user_json, id: "new-user" }, token: "same-token" });
      await respond(4, 200, { message: "Logged out" });
      await respond(3, 401, {});
      assert.equal(running.model.user[0].id, "new-user");
      assert.equal(storage.get("floodgate_admin:session_token"), "same-token");
      assert.ok(running.model.route instanceof router.Dashboard);
      assert.doesNotMatch(to_string(app.view(running.model)), /session expired/);
    });
  }
}

export async function child_effect_checks() {
  await with_environment(async ({ requests, respond }) => {
    const copied = [];
    Object.defineProperty(globalThis, "navigator", { configurable: true, value: {
      clipboard: { writeText: async (value) => { copied.push(value); } },
    } });
    const running = running_app([app.init()[0], effect.none()]);
    running.send(new app.OnRouteChange(new router.TenantDetail("tenant")));
    await respond(0, 200, tenant_json("tenant"));
    running.model.tenant_detail.pending_regenerate = new Some(new api.Primary());
    running.send(new app.TenantDetailMessage(new detail.CopyTenantId()));
    await new Promise(setImmediate);
    assert.equal(requests[1].url, "https://floodgate.example/api/tenants/tenant/secrets/1");
    assert.ok(running.model.tenant_detail.copy_state instanceof detail.CopySuccess);
    await respond(1, 200, { secret: "rotated" });
    assert.equal(running.model.tenant_detail.secret1_value, "rotated");
    running.model.tenant_detail.pending_delete = true;
    running.send(new app.TenantDetailMessage(new detail.CopyTenantId()));
    await new Promise(setImmediate);
    assert.equal(requests[2].method, "DELETE");
    assert.deepEqual(copied, ["tenant", "tenant"]);
    assert.ok(running.model.tenant_detail.copy_state instanceof detail.CopySuccess);
    let finish_copy;
    navigator.clipboard.writeText = () => new Promise((resolve) => { finish_copy = resolve; });
    running.send(new app.TenantDetailMessage(new detail.CopyTenantId()));
    running.send(new app.OnRouteChange(new router.TenantDetail("other")));
    await respond(3, 200, tenant_json("other"));
    finish_copy();
    await new Promise(setImmediate);
    assert.ok(running.model.tenant_detail.copy_state instanceof detail.CopyIdle);
  });
}

export async function document_state_checks() {
  await with_environment(() => {
    const running = running_app([app.init()[0], effect.none()]);
    running.send(new app.OnRouteChange(new router.DocumentDetail("tenant", "doc")));
    running.send(page_response(running.model, new app.DocumentDetailResponse(new Error(new api.ServerError(404, "")))));
    assert.ok(running.model.document_detail.state instanceof document.NotFound);
    assert.match(to_string(document.view(running.model.document_detail)), /Document not found/);
    assert.match(to_string(app.view(running.model)), /Document inspector unavailable/);
    for (const message of [new document.ViewBlob("sha"), new document.ViewTree("sha"), new document.ViewCommit("sha")]) {
      let model = document.init("tenant", "doc");
      model.state = new document.Loaded();
      assert.equal(model.summaries_loading, true);
      assert.equal(model.references_loading, true);
      const summaries = document.update(model, new document.SwitchTab(new document.SummariesTab()))[0];
      assert.doesNotMatch(to_string(document.view(summaries)), /No summaries yet/);
      const refs = document.update(model, new document.SwitchTab(new document.ReferencesTab()))[0];
      assert.doesNotMatch(to_string(document.view(refs)), /No refs yet/);
      model = document.update(model, message)[0];
      assert.ok(model.active_tab instanceof document.GitTab);
      assert.equal(model.git_loading, true);
      model = document.update(model, new document.SwitchTab(new document.SummariesTab()))[0];
      model = document.update(model, message)[0];
      assert.ok(model.active_tab instanceof document.GitTab);
      model = document.update(model, new document.GitLoadError("Object not found"))[0];
      assert.equal(model.git_loading, false);
      assert.match(to_string(document.view(model)), /Object not found/);
    }
  });
}
