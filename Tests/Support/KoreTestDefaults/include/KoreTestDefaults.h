#pragma once

/// The `UserDefaults.standard` domain this test process has of its own (`kore-tests-<pid>-<random>`),
/// or "" when none could be made.
const char *kore_test_defaults(void);
