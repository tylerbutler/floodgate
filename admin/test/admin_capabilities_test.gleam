@external(javascript, "./admin_capabilities_test_ffi.mjs", "inspector_checks")
pub fn inspector_gates_test() -> Nil

@external(javascript, "./admin_capabilities_test_ffi.mjs", "password_checks")
pub fn password_capabilities_test() -> Nil

@external(javascript, "./admin_capabilities_test_ffi.mjs", "url_checks")
pub fn api_and_snippet_urls_test() -> Nil

@external(javascript, "./admin_capabilities_test_ffi.mjs", "session_checks")
pub fn session_lifecycle_test() -> Nil

@external(javascript, "./admin_capabilities_test_ffi.mjs", "navigation_race_checks")
pub fn navigation_races_test() -> Nil

@external(javascript, "./admin_capabilities_test_ffi.mjs", "authentication_race_checks")
pub fn authentication_races_test() -> Nil

@external(javascript, "./admin_capabilities_test_ffi.mjs", "child_effect_checks")
pub fn pending_requests_retain_child_effects_test() -> Nil

@external(javascript, "./admin_capabilities_test_ffi.mjs", "document_state_checks")
pub fn retained_document_state_test() -> Nil
