use crate::auth::Error;

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Locale {
    En,
    Ru,
}

impl Locale {
    pub fn from_env() -> Self {
        let lang = ["LC_ALL", "LC_MESSAGES", "LANG"]
            .into_iter()
            .filter_map(|k| std::env::var(k).ok())
            .find(|s| !s.is_empty())
            .unwrap_or_default();
        if lang.to_lowercase().starts_with("ru") {
            Self::Ru
        } else {
            Self::En
        }
    }
}

macro_rules! translations {
    ($method:ident, $key:ident, $($item:ident => ($en:literal, $ru:literal)),+ $(,)?) => {
        impl Locale {
            pub fn $method(self, key: $key) -> &'static str {
                match (self, key) {
                    $((Self::En, $key::$item) => $en, (Self::Ru, $key::$item) => $ru),+
                }
            }
        }
    };
    ($($item:ident => ($en:literal, $ru:literal)),+ $(,)?) => {
        pub enum Text { $($item),+ }
        translations!(text, Text, $($item => ($en, $ru)),+);
    };
}

translations! {
    ChatGpt => ("Sign in with ChatGPT", "Войти через ChatGPT"),
    BaseUrl => ("Base URL", "Базовый URL"),
    Plan => ("Allow ChatGPT plan usage in your browser. Each new IC provider needs its own registration.", "В браузере разрешите приложению использовать вашу подписку ChatGPT. Для каждого нового провайдера IC войдите заново."),
    Codex => ("Sign in to OpenAI in your browser to get a Codex refresh token.", "Войдите в OpenAI через браузер, чтобы получить refresh token для Codex."),
    Reconnect => ("Reconnect an existing provider", "Повторное подключение (Reconnect)"),
    ReconnectHelp => ("In the IC provider form, click “Copy for Reconnect”. Paste only the two IDs, not credentials.", "В форме провайдера IC нажмите «Скопировать для Reconnect». Вставьте только два ID, без токенов."),
    Paste => ("Paste IDs", "Вставить ID"),
    Loaded => ("IDs loaded. Use the same ChatGPT account.", "ID приняты. Войдите в тот же аккаунт ChatGPT."),
    Continue => ("Continue with ChatGPT", "Продолжить с ChatGPT"),
    ContinueCodex => ("Sign in with OpenAI", "Войти через OpenAI"),
    Opening => ("Starting sign-in…", "Начинаем вход…"),
    Waiting => ("Waiting for browser approval", "Ожидаем подтверждения в браузере"),
    BrowserFailed => ("Couldn't open the default browser. Check your browser settings and try again.", "Не удалось открыть браузер по умолчанию. Проверьте его настройки и повторите попытку."),
    OpenAgain => ("Reopen browser", "Снова открыть браузер"),
    SignedIn => ("Sign-in complete", "Вход выполнен"),
    Cancelled => ("Sign-in canceled", "Вход отменён"),
    Failed => ("Sign-in failed", "Не удалось войти"),
    ReturnToCopy => ("Return to IC Authenticator to copy your credentials for Intellectual Club.", "Вернитесь в IC Authenticator и скопируйте данные для подключения к Intellectual Club."),
    ReturnToRetry => ("To try again, return to IC Authenticator and restart sign-in.", "Чтобы попробовать ещё раз, вернитесь в IC Authenticator."),
    ReturnToCheck => ("Return to IC Authenticator to see what went wrong and try again.", "Вернитесь в IC Authenticator, чтобы узнать причину ошибки и повторить вход."),
    CloseTab => ("You can close this tab", "Эту вкладку можно закрыть"),
    Or => ("or", "или"),
    Exchanging => ("Checking credentials…", "Проверяем данные…"),
    Cancel => ("Cancel", "Отменить"),
    Retry => ("Try again", "Повторить"),
    Back => ("Back", "Назад"),
    Success => ("Signed in. Ready to import.", "Вход выполнен. Данные готовы к импорту."),
    PlanEnabled => ("Eligible requests will use your ChatGPT plan. Manage usage in ChatGPT settings.", "Для запросов будет использоваться ваш тариф ChatGPT. Лимиты можно проверить в настройках ChatGPT."),
    CopyJson => ("Copy JSON for IC", "Скопировать JSON для IC"),
    CopyToken => ("Copy refresh token", "Скопировать refresh token"),
    Copied => ("Copied. Paste into IC, then clear your clipboard.", "Скопировано. Вставьте в IC, затем очистите буфер обмена."),
    Done => ("Done", "Готово"),
    Import => ("Import into Intellectual Club", "Импорт в Intellectual Club"),
    ImportPlan => ("In your Responses API provider, open Credentials and select Sign in with ChatGPT. Paste the JSON into IC Authenticator JSON and save.", "В провайдере Responses API откройте «Учетные данные» и выберите «Войти через ChatGPT». Вставьте JSON из IC Authenticator и сохраните."),
    ImportCodex => ("In your Responses API provider, open Credentials and select OpenAI OAuth (Codex). Paste the refresh token and save.", "В провайдере Responses API откройте «Учетные данные» и выберите OpenAI OAuth (Codex). Вставьте refresh token и сохраните."),
    Safety => ("This app doesn't save credentials or connect to IC. Paste secrets only into your own IC instance.", "Приложение не сохраняет токены и не подключается к IC. Вставляйте их только на своём сервере."),
    ClipboardFailed => ("Clipboard unavailable. Try again.", "Буфер обмена недоступен. Повторите попытку."),
}

translations! { error, Error,
    Reconnect => ("Copy the two IDs as JSON from the IC provider form.", "Скопируйте два ID в формате JSON из формы провайдера IC."),
    Listener => ("Can't start the local callback. Close any other sign-in attempt and retry.", "Не удалось открыть локальный порт. Закройте другие окна авторизации и повторите попытку."),
    Denied => ("Access was denied. Approve the requested permissions to continue.", "В доступе отказано. Для продолжения подтвердите запрошенные разрешения."),
    Callback => ("Invalid sign-in response or client ID. Check the selected account.", "Некорректный ответ или ID клиента. Проверьте выбранный аккаунт."),
    Network => ("Can't reach OpenAI. Check your internet connection.", "Не удалось связаться с OpenAI. Проверьте подключение к интернету."),
    Exchange => ("Couldn't exchange the authorization code. Sign in again.", "Не удалось обменять код авторизации. Войдите ещё раз."),
    MissingRefresh => ("OpenAI didn't issue a refresh token. Sign in again.", "OpenAI не выдал refresh token. Войдите ещё раз."),
    NoPlan => ("ChatGPT plan use was not granted. Allow plan usage during sign-in.", "Нет разрешения на использование тарифа ChatGPT. Предоставьте его при входе."),
    Identity => ("Couldn't verify the OpenAI identity. Check the system clock and try again.", "Не удалось проверить данные аккаунта OpenAI. Проверьте системное время и повторите попытку."),
    Timeout => ("Sign-in timed out. Start again.", "Время ожидания истекло. Начните вход заново."),
    Internal => ("Couldn't start sign-in. Restart IC Authenticator.", "Не удалось начать вход. Перезапустите IC Authenticator."),
}
