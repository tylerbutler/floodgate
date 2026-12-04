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

function with_environment(check) {
  const keys = ["window", "document", "localStorage", "fetch"];
  const originals = keys.map((key) => Object.getOwnPropertyDescriptor(globalThis, key));
  const requests = [];
  const storage = new Map([["floodgate_admin:session_token", "test-token"]]);
  const location = { origin: "https://floodgate.example", pathname: "/admin/login", search: "" };
  try {
    globalThis.window = {
      location,
      history: { pushState() {} },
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
      // These checks exercise request dispatch, not asynchronous response decoding.
      return new Promise(() => {});
    };
    check({ requests, location, storage });
  } finally {
    keys.forEach((key, index) => {
      if (originals[index]) Object.defineProperty(globalThis, key, originals[index]);
      else delete globalThis[key];
    });
  }
}

function perform(pending) {
  const ignore = () => {};
  effect.perform(pending, ignore, ignore, ignore, ignore, ignore);
}

function step(model, message) {
  const [updated, pending] = app.update(model, message);
  perform(pending);
  return updated;
}

export function inspector_checks() {
  with_environment(({ requests, location }) => {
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
      model = step(model, new app.MeResponse(new Ok(new api.User("id", "email", "Admin", 0))));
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
      model = step(model, new app.GetTenantResponse(new Ok(new api.TenantWithSecrets("tenant", "Tenant", "one", "two"))));
      const html = to_string(app.view(model));
      assert.match(html, /Inspector unavailable/);
      assert.doesNotMatch(html, /href="[^"]*\/documents/);
      requests.length = 0;
      step(model, new app.OnRouteChange(new router.Tenants()));
      assert.equal(requests[0].url, "https://floodgate.example/api/tenants");
      requests.length = 0;
    }
  });
  with_environment(({ requests, location, storage }) => {
    storage.clear();
    location.pathname = "/admin/tenants/tenant/documents/doc";
    let model = app.init()[0];
    assert.ok(model.route instanceof router.Login);
    model = step(model, new app.MeResponse(new Ok(new api.User("id", "email", "Admin", 0))));
    assert.ok(model.route instanceof router.DocumentDetail);
    assert.match(to_string(app.view(model)), /Document inspector unavailable/);
    assert.deepEqual(requests, []);
  });
}

export function password_checks() {
  with_environment(({ requests }) => {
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

export function url_checks() {
  with_environment(({ requests, location }) => {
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
