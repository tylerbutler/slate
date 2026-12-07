//// Startup and irreversible failure checks run in disposable Erlang VMs.

pub fn concurrent_cold_start_and_service_loss_test() -> Nil {
  cold_start()
}

pub fn cold_start_survives_starting_caller_death_test() -> Nil {
  caller_death()
}

pub fn lifetime_startup_errors_are_normalized_test() -> Nil {
  normalization()
}

@external(erlang, "lifetime_startup_test_ffi", "cold_start")
fn cold_start() -> Nil

@external(erlang, "lifetime_startup_test_ffi", "caller_death")
fn caller_death() -> Nil

@external(erlang, "lifetime_startup_test_ffi", "normalization")
fn normalization() -> Nil
