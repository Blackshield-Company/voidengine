#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_shell::init())
        .plugin(tauri_plugin_dialog::init())
        .setup(|app| {
            if cfg!(debug_assertions) {
                app.handle().plugin(
                    tauri_plugin_log::Builder::default()
                        .level(log::LevelFilter::Info)
                        .build(),
                )?;
            }
            Ok(())
        })
        .manage(commands::StudioState::default())
        .manage(edserver::EdServer::default())
        .manage(play::Play::default())
        .invoke_handler(tauri::generate_handler![
            commands::pick_project_folder,
            commands::load_project,
            commands::run_command,
            commands::discover_projects_in_parent,
            commands::get_default_projects,
            commands::launch_options,
            commands::new_project,
            agent::agent_request,
            edserver::ed_start,
            edserver::ed_attach,
            edserver::ed_request,
            edserver::ed_stop,
            edserver::ed_status,
            play::play_start,
            play::play_stop,
            play::play_status,
            play::watch_start,
            play::watch_stop,
            play::example_supports_shots,
            play::engine_frame,
            play::read_shot,
            play::list_files,
            play::list_plugin_dirs,
            play::open_source,
            play::run_make,
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}

mod agent;
mod commands;
mod edserver;
mod play;
mod proc_util;
