//// URL routing for the Floodgate Admin app.

import gleam/uri.{type Uri}

/// Application routes
pub type Route {
  Login
  Register
  Dashboard
  Tenants
  TenantNew
  TenantDetail(id: String)
  DocumentList(tenant_id: String)
  DocumentDetail(tenant_id: String, document_id: String)
  NotFound
}

/// Parse a URI into a Route
pub fn parse(uri: Uri) -> Route {
  case uri.path_segments(uri.path) {
    ["admin"] -> Login
    ["admin", ""] -> Login
    ["admin", "login"] -> Login
    ["admin", "register"] -> Register
    ["admin", "dashboard"] -> Dashboard
    ["admin", "tenants"] -> Tenants
    ["admin", "tenants", "new"] -> TenantNew
    ["admin", "tenants", tenant_id, "documents"] ->
      case uri.percent_decode(tenant_id) {
        Ok(tenant_id) -> DocumentList(tenant_id)
        Error(_) -> NotFound
      }
    ["admin", "tenants", tenant_id, "documents", document_id] ->
      case uri.percent_decode(tenant_id), uri.percent_decode(document_id) {
        Ok(tenant_id), Ok(document_id) -> DocumentDetail(tenant_id, document_id)
        _, _ -> NotFound
      }
    ["admin", "tenants", id] ->
      case uri.percent_decode(id) {
        Ok(id) -> TenantDetail(id)
        Error(_) -> NotFound
      }
    _ -> NotFound
  }
}

/// Convert a Route to a path string
pub fn to_path(route: Route) -> String {
  case route {
    Login -> "/admin/login"
    Register -> "/admin/register"
    Dashboard -> "/admin/dashboard"
    Tenants -> "/admin/tenants"
    TenantNew -> "/admin/tenants/new"
    TenantDetail(id) -> "/admin/tenants/" <> uri.percent_encode(id)
    DocumentList(tenant_id) ->
      "/admin/tenants/" <> uri.percent_encode(tenant_id) <> "/documents"
    DocumentDetail(tenant_id, document_id) ->
      "/admin/tenants/"
      <> uri.percent_encode(tenant_id)
      <> "/documents/"
      <> uri.percent_encode(document_id)
    NotFound -> "/admin/404"
  }
}
