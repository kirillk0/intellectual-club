use super::*;

fn render(ctx: &egui::Context, app: &mut App, events: Vec<egui::Event>) -> String {
    let input = egui::RawInput {
        screen_rect: Some(egui::Rect::from_min_size(
            egui::Pos2::ZERO,
            egui::vec2(600.0, 510.0),
        )),
        events,
        ..Default::default()
    };
    let output = ctx.run(input, |ctx| app.render(ctx));
    let mut text = String::new();
    for shape in output.shapes {
        if let egui::Shape::Text(t) = shape.shape {
            let rect = t.galley.rect.translate(t.pos.to_vec2());
            assert!(rect.right() <= 600.0 && rect.bottom() <= 510.0, "{rect:?}");
            text.push_str(t.galley.text());
        }
    }
    text
}

#[test]
fn localized_setup_and_success_show_import_guidance_but_no_secret() {
    let ctx = egui::Context::default();
    let mut app = App::new(&ctx, egui::ColorImage::example());
    for locale in [Locale::En, Locale::Ru] {
        app.locale = locale;
        for codex in [false, true] {
            app.codex = codex;
            app.screen = Screen::Setup;
            let text = render(&ctx, &mut app, vec![]);
            assert!(text.contains(locale.text(if codex { ContinueCodex } else { Continue })));
            assert!(text.contains(if codex { CODEX_URL } else { RESOURCE }));
            assert_eq!(text.contains("wss://api.openai.com/v1"), !codex);
            assert!(text.contains(locale.text(if codex { ImportCodex } else { ImportPlan })));
            app.screen = Screen::Ready(Secret::new("secret-marker".into()), None);
            let text = render(&ctx, &mut app, vec![]);
            assert!(text.contains(locale.text(if codex { CopyToken } else { CopyJson })));
            assert!(!text.contains("secret-marker"));
        }
    }
}

#[test]
fn reconnect_paste_accepts_only_the_pair_and_never_echoes_input() {
    let ctx = egui::Context::default();
    let mut app = App::new(&ctx, egui::ColorImage::example());
    app.reconnect = true;
    let ids = r#"{"client_id":"oaiapp_test","ext_agent_host_id":"urn:uuid:12345678-1234-4321-b234-0123456789ab"}"#;
    let text = render(&ctx, &mut app, vec![egui::Event::Paste(ids.into())]);
    assert!(text.contains(app.locale.text(Loaded)));
    assert!(matches!(app.ids, Some(Ok(_))));
    let text = render(
        &ctx,
        &mut app,
        vec![egui::Event::Paste("secret-marker".into())],
    );
    assert!(!text.contains("secret-marker"));
    assert!(matches!(app.ids, Some(Err(Error::Reconnect))));
}

// Deliberately leave the event queue unpolled: the system browser must never be opened here.
fn pending() -> Attempt {
    let Screen::Pending(attempt) = Attempt::start(
        Flow::ChatGpt(Registration::new()),
        Locale::En,
        egui::Context::default(),
    ) else {
        panic!()
    };
    attempt
}

#[tokio::test(start_paused = true)]
async fn pending_sign_in_expires_after_five_minutes() {
    let start = tokio::time::Instant::now();
    let mut attempt = pending();
    (&mut attempt.worker).await.unwrap();
    assert_eq!(start.elapsed().as_secs(), 300);
    assert!(matches!(
        attempt.events.try_recv(),
        Ok(Event::Progress(Progress::Waiting(_)))
    ));
    assert!(matches!(
        attempt.poll(),
        Some(Screen::Failed(_, Error::Timeout))
    ));
}

#[tokio::test]
async fn cancellation_aborts_the_waiting_worker() {
    tokio::time::timeout(std::time::Duration::from_secs(2), async {
        let attempt = pending();
        while attempt.events.try_recv().is_err() {
            tokio::task::yield_now().await;
        }
        let worker = attempt.worker.abort_handle();
        drop(attempt);
        while !worker.is_finished() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
}
