//! PID 1 starts the private workloads and the unprivileged ingress.
#[cfg(target_os = "linux")]
mod health;
#[cfg(target_os = "linux")]
mod isolation;
#[cfg(target_os = "linux")]
mod supervision;

fn main() -> std::process::ExitCode {
    #[cfg(target_os = "linux")]
    {
        let outcome = if std::env::args().nth(1).as_deref() == Some("health") {
            health::serve()
        } else if std::env::args().nth(1).as_deref() == Some("relay") {
            isolation::relay::run()
        } else {
            supervision::run()
        };
        match outcome {
            Ok(()) => std::process::ExitCode::SUCCESS,
            Err(message) => {
                eprintln!("Runtime startup or supervision failed: {message}");
                std::process::ExitCode::FAILURE
            }
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        eprintln!("The isolated deployment requires Linux.");
        std::process::ExitCode::FAILURE
    }
}
