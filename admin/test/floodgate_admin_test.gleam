import gleam/list
import gleam/option
import gleam/uri.{type Uri}
import gleeunit
import gleeunit/should

import floodgate_admin/api
import floodgate_admin/page/document_detail
import floodgate_admin/page/document_list
import floodgate_admin/page/tenant
import floodgate_admin/page/tenant_detail
import floodgate_admin/page/tenant_new
import floodgate_admin/router

pub fn main() -> Nil {
  gleeunit.main()
}

// Router tests

pub fn parse_login_route_test() -> Nil {
  let uri = uri_from_path("/admin/login")
  router.parse(uri)
  |> should.equal(router.Login)
}

pub fn parse_register_route_test() -> Nil {
  let uri = uri_from_path("/admin/register")
  router.parse(uri)
  |> should.equal(router.Register)
}

pub fn parse_dashboard_route_test() -> Nil {
  let uri = uri_from_path("/admin/dashboard")
  router.parse(uri)
  |> should.equal(router.Dashboard)
}

pub fn parse_tenants_route_test() -> Nil {
  let uri = uri_from_path("/admin/tenants")
  router.parse(uri)
  |> should.equal(router.Tenants)
}

pub fn parse_tenant_detail_route_test() -> Nil {
  let uri = uri_from_path("/admin/tenants/abc123")
  router.parse(uri)
  |> should.equal(router.TenantDetail("abc123"))
}

pub fn parse_unknown_route_test() -> Nil {
  let uri = uri_from_path("/unknown/path")
  router.parse(uri)
  |> should.equal(router.NotFound)
}

pub fn parse_root_admin_route_test() -> Nil {
  let uri = uri_from_path("/admin")
  router.parse(uri)
  |> should.equal(router.Login)
}

pub fn to_path_login_test() -> Nil {
  router.to_path(router.Login)
  |> should.equal("/admin/login")
}

pub fn to_path_dashboard_test() -> Nil {
  router.to_path(router.Dashboard)
  |> should.equal("/admin/dashboard")
}

pub fn to_path_tenant_detail_test() -> Nil {
  router.to_path(router.TenantDetail("tenant-123"))
  |> should.equal("/admin/tenants/tenant-123")
}

pub fn route_path_data_round_trips_once_test() -> Nil {
  let tenant = "tenant /?#%2F"
  let document = "doc /?#%25"
  let encoded_tenant = "tenant%20%2F%3F%23%252F"
  let encoded_document = "doc%20%2F%3F%23%2525"
  let tenant_path = "/admin/tenants/" <> encoded_tenant
  list.each(
    [
      #(router.TenantDetail(tenant), tenant_path),
      #(router.DocumentList(tenant), tenant_path <> "/documents"),
      #(
        router.DocumentDetail(tenant, document),
        tenant_path <> "/documents/" <> encoded_document,
      ),
    ],
    fn(example) {
      router.to_path(example.0) |> should.equal(example.1)
      router.parse(uri_from_path(example.1)) |> should.equal(example.0)
    },
  )
}

pub fn parse_tenant_new_route_test() -> Nil {
  let uri = uri_from_path("/admin/tenants/new")
  router.parse(uri)
  |> should.equal(router.TenantNew)
}

pub fn to_path_tenant_new_test() -> Nil {
  router.to_path(router.TenantNew)
  |> should.equal("/admin/tenants/new")
}

pub fn regenerate_requires_exact_confirmation_test() -> Nil {
  let model = tenant_detail.init("tenant-123")
  let model =
    tenant_detail.update(model, tenant_detail.RequestRegenerate(api.Primary)).0
  let model =
    tenant_detail.update(
      model,
      tenant_detail.UpdateRegenerateConfirmation(api.Primary, "regenerate"),
    ).0
  let model =
    tenant_detail.update(model, tenant_detail.ConfirmRegenerate(api.Primary)).0

  tenant_detail.get_pending_regenerate(model)
  |> should.equal(option.None)
}

pub fn regenerate_accepts_exact_confirmation_test() -> Nil {
  let model = tenant_detail.init("tenant-123")
  let model =
    tenant_detail.update(model, tenant_detail.RequestRegenerate(api.Standby)).0
  let model =
    tenant_detail.update(
      model,
      tenant_detail.UpdateRegenerateConfirmation(api.Standby, "REGENERATE"),
    ).0
  let model =
    tenant_detail.update(model, tenant_detail.ConfirmRegenerate(api.Standby)).0

  tenant_detail.get_pending_regenerate(model)
  |> should.equal(option.Some(api.Standby))
}

pub fn secret_slot_rotation_preserves_the_other_slot_test() -> Nil {
  let model =
    tenant_detail.init("tenant")
    |> tenant_detail.set_loaded("Tenant", "primary-old", "standby-old")

  list.each([api.Primary, api.Standby], fn(slot) {
    let updated =
      model
      |> tenant_detail.start_regenerate_loading(slot)
      |> tenant_detail.set_regenerate_success(slot, "new-secret")
    case slot {
      api.Primary -> {
        updated.secret1_value |> should.equal("new-secret")
        updated.secret2_value |> should.equal("standby-old")
        updated.secret1_visible |> should.equal(True)
        updated.secret2_visible |> should.equal(False)
      }
      api.Standby -> {
        updated.secret1_value |> should.equal("primary-old")
        updated.secret2_value |> should.equal("new-secret")
        updated.secret1_visible |> should.equal(False)
        updated.secret2_visible |> should.equal(True)
      }
    }
  })
}

pub fn secret_slots_serialize_to_server_paths_test() -> Nil {
  api.secret_slot_to_path(api.Primary) |> should.equal("1")
  api.secret_slot_to_path(api.Standby) |> should.equal("2")
}

pub fn malformed_request_urls_return_api_errors_test() -> Nil {
  list.each(["/api/tenants", "ftp://example.com/api/tenants"], fn(url) {
    api.parse_request_url(url)
    |> should.equal(Error(api.NetworkError("Invalid request URL")))
  })
  let assert Ok(request) =
    api.parse_request_url("https://example.com/api/tenants")
  request.host |> should.equal("example.com")
  request.path |> should.equal("/api/tenants")
}

pub fn sequence_jump_validates_input_before_loading_test() -> Nil {
  let model =
    document_detail.init("tenant", "document")
    |> document_detail.update(document_detail.DeltasLoaded([]))
    |> fn(result) { result.0 }

  list.each(["", "-1", "1.5", "invalid"], fn(input) {
    let updated =
      model
      |> document_detail.update(document_detail.UpdateSequenceInput(input))
      |> fn(result) { result.0 }
      |> document_detail.update(document_detail.JumpToSequence)
      |> fn(result) { result.0 }
    updated.deltas_loading |> should.equal(False)
    updated.deltas_from |> should.equal(-1)
    updated.jump_target |> should.equal(option.None)
    updated.deltas_error
    |> should.equal(option.Some("Enter a whole sequence number (0 or higher)."))
  })

  list.each([#(" 42 ", 42, 41), #("0", 0, -1)], fn(example) {
    let updated =
      model
      |> document_detail.update(document_detail.UpdateSequenceInput(example.0))
      |> fn(result) { result.0 }
      |> document_detail.update(document_detail.JumpToSequence)
      |> fn(result) { result.0 }
    updated.deltas_loading |> should.equal(True)
    updated.deltas_from |> should.equal(example.2)
    updated.jump_target |> should.equal(option.Some(example.1))
    updated.deltas_error |> should.equal(option.None)
  })
}

pub fn copy_success_is_exposed_to_the_view_test() -> Nil {
  let model = tenant_detail.init("tenant-123")
  let model =
    tenant_detail.update(model, tenant_detail.CopyFinished("Tenant ID", True)).0

  model.copy_state
  |> should.equal(tenant_detail.CopySuccess("Tenant ID copied."))
}

// API error presentation (HARDEN)

pub fn session_expired_detects_401_and_403_test() -> Nil {
  api.is_session_expired(api.ServerError(401, ""))
  |> should.equal(True)
  api.is_session_expired(api.ServerError(403, ""))
  |> should.equal(True)
  api.is_session_expired(api.ServerError(500, ""))
  |> should.equal(False)
  api.is_session_expired(api.NetworkError("x"))
  |> should.equal(False)
}

pub fn error_message_distinguishes_failure_kinds_test() -> Nil {
  let network = api.error_message(api.NetworkError("x"))
  let rate = api.error_message(api.ServerError(429, ""))
  let server = api.error_message(api.ServerError(500, ""))
  let missing = api.error_message(api.ServerError(404, ""))

  { network == rate } |> should.equal(False)
  { rate == server } |> should.equal(False)
  { server == missing } |> should.equal(False)
  { network == server } |> should.equal(False)
}

// Direct sequence access — `from` is exclusive (POLISH)

pub fn sequence_to_from_is_exclusive_test() -> Nil {
  document_detail.sequence_to_from(5000)
  |> should.equal(4999)
  document_detail.sequence_to_from(1)
  |> should.equal(0)
  document_detail.sequence_to_from(0)
  |> should.equal(-1)
}

pub fn document_detail_starts_with_operations_loading_test() -> Nil {
  let model = document_detail.init("tenant", "document")

  model.deltas_loading
  |> should.equal(True)
}

pub fn delta_actions_are_ignored_while_loading_test() -> Nil {
  let model =
    document_detail.init("tenant", "document")
    |> document_detail.update(document_detail.DeltasLoaded([]))
    |> fn(result) { result.0 }
    |> document_detail.update(document_detail.UpdateSequenceInput("500"))
    |> fn(result) { result.0 }
    |> document_detail.update(document_detail.JumpToSequence)
    |> fn(result) { result.0 }

  model.deltas_from
  |> should.equal(499)

  let unchanged =
    document_detail.update(model, document_detail.ReloadOperationsFromStart).0

  unchanged.deltas_from
  |> should.equal(499)
}

pub fn git_navigation_is_ignored_while_loading_test() -> Nil {
  let model = document_detail.init("tenant", "document")
  let model = document_detail.update(model, document_detail.ViewBlob("sha-a")).0
  let model = document_detail.update(model, document_detail.ViewTree("sha-b")).0

  model.git_view
  |> should.equal(document_detail.GitBlobView("sha-a", option.None))
}

// Accessible tab keyboard model (POLISH)

pub fn tab_step_moves_and_wraps_test() -> Nil {
  // all_tabs order: OpStream, Metadata, Summaries, Refs, Git
  document_detail.tab_step(document_detail.OperationStreamTab, "ArrowRight")
  |> should.equal(document_detail.MetadataTab)
  document_detail.tab_step(document_detail.OperationStreamTab, "ArrowLeft")
  |> should.equal(document_detail.GitTab)
  document_detail.tab_step(document_detail.GitTab, "ArrowRight")
  |> should.equal(document_detail.OperationStreamTab)
  document_detail.tab_step(document_detail.ReferencesTab, "Home")
  |> should.equal(document_detail.OperationStreamTab)
  document_detail.tab_step(document_detail.OperationStreamTab, "End")
  |> should.equal(document_detail.GitTab)
  // A non-navigation key leaves the selection unchanged.
  document_detail.tab_step(document_detail.ReferencesTab, "a")
  |> should.equal(document_detail.ReferencesTab)
}

// Client-side search and sort (POLISH)

pub fn visible_tenants_filters_case_insensitively_test() -> Nil {
  let tenants = [
    tenant.Tenant("id-b", "Beta"),
    tenant.Tenant("id-a", "alpha"),
    tenant.Tenant("id-c", "Gamma"),
  ]

  tenant.visible_tenants(tenants, "ALP", tenant.NameAscending)
  |> should.equal([tenant.Tenant("id-a", "alpha")])

  // No data vs no results: a non-matching query yields an empty list.
  tenant.visible_tenants(tenants, "zzz", tenant.NameAscending)
  |> should.equal([])

  tenant.visible_tenants(tenants, "", tenant.NameAscending)
  |> list.map(fn(tenant) { tenant.id })
  |> should.equal(["id-a", "id-b", "id-c"])
}

pub fn visible_documents_search_and_active_first_test() -> Nil {
  let documents = [
    document_list.Document("doc-1", "t", 10, False),
    document_list.Document("doc-2", "t", 50, True),
    document_list.Document("other", "t", 5, True),
  ]

  document_list.visible_documents(
    documents,
    "doc",
    document_list.SequenceDescending,
  )
  |> list.map(fn(document) { document.id })
  |> should.equal(["doc-2", "doc-1"])

  document_list.visible_documents(documents, "", document_list.ActiveFirst)
  |> list.map(fn(document) { document.id })
  |> should.equal(["doc-2", "other", "doc-1"])
}

// Duplicate destructive/mutation submits are ignored (HARDEN)

pub fn tenant_new_ignores_submit_while_submitting_test() -> Nil {
  let model = tenant_new.init()
  let model = tenant_new.update(model, tenant_new.UpdateName("My App")).0
  let model = tenant_new.update(model, tenant_new.Submit).0
  // The parent starts the request, moving the form into its submitting state.
  let model = tenant_new.start_loading(model)
  // A second submit while in flight must not queue another create.
  let model = tenant_new.update(model, tenant_new.Submit).0

  tenant_new.get_pending_submit(model)
  |> should.equal(option.None)
}

// Helper to create a URI from a path
fn uri_from_path(path: String) -> Uri {
  uri.Uri(
    scheme: option.None,
    userinfo: option.None,
    host: option.None,
    port: option.None,
    path: path,
    query: option.None,
    fragment: option.None,
  )
}
