package tests

// Shared world bootstrap lives in tests/common so per-package test suites
// (moonhug/packages/<name>/tests — docs/Plugins.md) can import it too. The
// central suite keeps the short names through these aliases.
//
// RULE: this package never imports "haati:packages/..." — core tests test core;
// a package's tests live WITH the package and die with it on uninstall.

import common "common"

TestCtx :: common.TestCtx
setup :: common.setup
teardown :: common.teardown
test_ctx_begin :: common.test_ctx_begin
test_ctx_end :: common.test_ctx_end
with_test_ctx :: common.with_test_ctx
setup_undo :: common.setup_undo
teardown_undo :: common.teardown_undo
find_transform_named :: common.find_transform_named
_remove_tree :: common.remove_tree
