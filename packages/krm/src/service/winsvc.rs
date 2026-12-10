//! The Windows side of `krm service` (26 §11.2): SCM actions through `windows-service`, and `krm run
//! --windows-service`, the entry the SCM starts (a stop or shutdown control stops the agent like Ctrl-C does).

use std::ffi::OsString;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use windows_service::service::{
    ServiceAccess, ServiceAction, ServiceActionType, ServiceControl, ServiceControlAccept, ServiceErrorControl,
    ServiceExitCode, ServiceFailureActions, ServiceFailureResetPeriod, ServiceInfo, ServiceSidType, ServiceStartType,
    ServiceState, ServiceStatus, ServiceType,
};
use windows_service::service_control_handler::{self, ServiceControlHandlerResult};
use windows_service::service_dispatcher;
use windows_service::service_manager::{ServiceManager, ServiceManagerAccess};

use super::{SERVICE_NAME, Scm, ScmParams};

fn err(e: windows_service::Error) -> String {
    format!("service manager: {e}")
}

fn manager(access: ServiceManagerAccess) -> Result<ServiceManager, String> {
    ServiceManager::local_computer(None::<&str>, access).map_err(err)
}

pub fn exec(scm: &Scm) -> Result<(), String> {
    match scm {
        Scm::Create(p) => create(p),
        Scm::Delete => {
            let svc = manager(ServiceManagerAccess::CONNECT)?
                .open_service(SERVICE_NAME, ServiceAccess::DELETE)
                .map_err(err)?;
            svc.delete().map_err(err)
        }
        Scm::Start => {
            let svc = manager(ServiceManagerAccess::CONNECT)?
                .open_service(SERVICE_NAME, ServiceAccess::START)
                .map_err(err)?;
            svc.start::<&str>(&[]).map_err(err)
        }
        Scm::Stop => stop(),
        Scm::Status => {
            let svc = manager(ServiceManagerAccess::CONNECT)?
                .open_service(SERVICE_NAME, ServiceAccess::QUERY_STATUS)
                .map_err(err)?;
            let st = svc.query_status().map_err(err)?;
            println!("{SERVICE_NAME}: {:?} (pid {:?})", st.current_state, st.process_id);
            Ok(())
        }
    }
}

fn create(p: &ScmParams) -> Result<(), String> {
    let info = ServiceInfo {
        name: p.name.clone().into(),
        display_name: p.display_name.clone().into(),
        service_type: ServiceType::OWN_PROCESS,
        start_type: ServiceStartType::AutoStart,
        error_control: ServiceErrorControl::Normal,
        executable_path: p.executable.clone(),
        launch_arguments: p.arguments.iter().map(OsString::from).collect(),
        dependencies: vec![],
        account_name: p.account.clone().map(OsString::from),
        account_password: None,
    };
    let access = ServiceAccess::CHANGE_CONFIG | ServiceAccess::START | ServiceAccess::QUERY_STATUS;
    let svc = manager(ServiceManagerAccess::CONNECT | ServiceManagerAccess::CREATE_SERVICE)?
        .create_service(&info, access)
        .map_err(err)?;
    svc.set_description(&p.description).map_err(err)?;
    svc.set_config_service_sid_info(ServiceSidType::Unrestricted).map_err(err)?;
    let actions = p.restarts.iter().map(|d| ServiceAction { action_type: ServiceActionType::Restart, delay: *d });
    svc.update_failure_actions(ServiceFailureActions {
        reset_period: ServiceFailureResetPeriod::After(p.reset),
        reboot_msg: None,
        command: None,
        actions: Some(actions.collect()),
    })
    .map_err(err)?;
    svc.set_failure_actions_on_non_crash_failures(true).map_err(err)
}

/// Stops the service and waits until it is stopped (30 s at most); a stopped or missing service is fine.
fn stop() -> Result<(), String> {
    let Ok(svc) = manager(ServiceManagerAccess::CONNECT)?
        .open_service(SERVICE_NAME, ServiceAccess::STOP | ServiceAccess::QUERY_STATUS)
    else {
        return Ok(());
    };
    if svc.query_status().map_err(err)?.current_state == ServiceState::Stopped {
        return Ok(());
    }
    let _ = svc.stop();
    let deadline = Instant::now() + Duration::from_secs(30);
    while Instant::now() < deadline {
        if svc.query_status().map_err(err)?.current_state == ServiceState::Stopped {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    Err("the krm service did not stop within 30 s".into())
}

/// What the service runs: the agent, stopped when the given callback's sender fires.
pub type Body = Box<dyn FnOnce(Box<dyn Fn() + Send + Sync>) -> Result<(), String> + Send>;

static BODY: OnceLock<std::sync::Mutex<Option<Body>>> = OnceLock::new();

windows_service::define_windows_service!(ffi_service_main, service_main);

/// Hands the thread to the SCM dispatcher; `body` runs on the service thread with a stop trigger. Returns when the
/// service has stopped. Fails when not started by the SCM.
pub fn dispatch(body: Body) -> Result<(), String> {
    BODY.get_or_init(|| std::sync::Mutex::new(None)).lock().expect("lock").replace(body);
    service_dispatcher::start(SERVICE_NAME, ffi_service_main).map_err(|e| {
        format!("not started by the Windows service manager ({e}); use `krm run` without --windows-service")
    })
}

fn status(state: ServiceState, code: u32) -> ServiceStatus {
    ServiceStatus {
        service_type: ServiceType::OWN_PROCESS,
        current_state: state,
        controls_accepted: if state == ServiceState::Running {
            ServiceControlAccept::STOP | ServiceControlAccept::SHUTDOWN
        } else {
            ServiceControlAccept::empty()
        },
        exit_code: ServiceExitCode::Win32(code),
        checkpoint: 0,
        wait_hint: Duration::from_secs(if state == ServiceState::StopPending { 15 } else { 0 }),
        process_id: None,
    }
}

fn service_main(_args: Vec<OsString>) {
    let Some(body) = BODY.get().and_then(|m| m.lock().ok()?.take()) else { return };
    let (tx, rx) = std::sync::mpsc::channel::<()>();
    let stop_tx = std::sync::Mutex::new(Some(tx));
    let handler = move |control| match control {
        ServiceControl::Stop | ServiceControl::Shutdown => {
            if let Some(tx) = stop_tx.lock().ok().and_then(|mut t| t.take()) {
                let _ = tx.send(());
            }
            ServiceControlHandlerResult::NoError
        }
        ServiceControl::Interrogate => ServiceControlHandlerResult::NoError,
        _ => ServiceControlHandlerResult::NotImplemented,
    };
    let Ok(handle) = service_control_handler::register(SERVICE_NAME, handler) else { return };
    let _ = handle.set_service_status(status(ServiceState::Running, 0));
    // the stop trigger waits on the control channel on its own thread and calls the agent's stop
    let rx = std::sync::Mutex::new(Some(rx));
    let result = body(Box::new(move || {
        if let Some(rx) = rx.lock().ok().and_then(|mut r| r.take()) {
            let _ = rx.recv();
        }
    }));
    let code = match &result {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("krm: {e}");
            1
        }
    };
    let _ = handle.set_service_status(status(ServiceState::Stopped, code));
}
