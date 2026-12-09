import Testing

// These suites swap process-wide CLI/network seams; serialize them together or a test captures the wrong fake.
@Suite("host overrides", .serialized)
struct HostOverrideTests {}
