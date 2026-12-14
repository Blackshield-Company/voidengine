package voidengine

// Localised strings of the shared menus (Game_Menu, Game_Result): a small
// table, English plus one Cyrillic, one Greek and one Latin Extended set, so
// every starter's Title / Pause / Settings / Controls / result screens can
// switch language from the Settings page (game_menu_enable_language) and the
// text system (text.odin) is exercised by real menus. Games add their own
// strings the same way: an enum of keys and a [Game_Lang][Key]string table.
//
//   ve.game_menu_enable_language(&menu)          // Language + Text sample rows
//   label := ve.game_text(menu.settings.language, .Play)

Game_Lang :: enum u8 {
    English,
    Russian,
    Greek,
    Czech,
}

// Language names in their own language (the Settings choice row), in
// Game_Lang order.
GAME_LANG_NAMES := [len(Game_Lang)]string{"English", "Русский", "Ελληνικά", "Čeština"}

// Settings file keys (settings.cfg `language en`).
GAME_LANG_KEYS := [Game_Lang]string{
    .English = "en",
    .Russian = "ru",
    .Greek   = "el",
    .Czech   = "cs",
}

Game_Text_Key :: enum u8 {
    Play, Settings, Controls, Quit,
    Resume, Title, Paused,
    Master_Volume, Music, Effects, Fullscreen, Quality, Language, Text_Sample,
    Back, Reset_Defaults,
    Play_Again,
    On, Off,
    Choose, Pauses_In_Game,
    Press_Key, Move_Stick,
    Sample, // a pangram in the language (the Text sample row)
    // genre Phase 2 rows (local play, rhythm, rumble, touch)
    Local_Play, Split_Screen, Auto, Top_Bottom, Side_By_Side, Player, Solo,
    Rumble, Rumble_Strength, Touch_Controls, Calibrate,
}

@(rodata)
GAME_TEXT := [Game_Lang][Game_Text_Key]string{
    .English = {
        .Play = "Play", .Settings = "Settings", .Controls = "Controls", .Quit = "Quit",
        .Resume = "Resume", .Title = "Title", .Paused = "Paused",
        .Master_Volume = "Master volume", .Music = "Music", .Effects = "Effects", .Fullscreen = "Fullscreen",
        .Quality = "Quality", .Language = "Language", .Text_Sample = "Text sample",
        .Back = "Back", .Reset_Defaults = "Reset to defaults", .Play_Again = "Play again",
        .On = "On", .Off = "Off",
        .Choose = "to choose", .Pauses_In_Game = "pauses in game",
        .Press_Key = "Press a key, button or mouse button (Esc cancels)",
        .Move_Stick = "Push a stick or move the mouse (Esc cancels)",
        .Sample = "The quick brown fox jumps over the lazy dog",
        .Local_Play = "Local multiplayer", .Split_Screen = "Split screen", .Auto = "Auto", .Top_Bottom = "Top / bottom",
        .Side_By_Side = "Side by side", .Player = "Player", .Solo = "Solo", .Rumble = "Rumble", .Rumble_Strength = "Rumble strength",
        .Touch_Controls = "Touch controls", .Calibrate = "Calibrate timing",
    },
    .Russian = {
        .Play = "Играть", .Settings = "Настройки", .Controls = "Управление", .Quit = "Выход",
        .Resume = "Продолжить", .Title = "Главное меню", .Paused = "Пауза",
        .Master_Volume = "Общая громкость", .Music = "Музыка", .Effects = "Эффекты", .Fullscreen = "Полный экран",
        .Quality = "Качество", .Language = "Язык", .Text_Sample = "Образец текста",
        .Back = "Назад", .Reset_Defaults = "Сбросить", .Play_Again = "Ещё раз",
        .On = "Вкл", .Off = "Выкл",
        .Choose = "— выбрать", .Pauses_In_Game = "— пауза в игре",
        .Press_Key = "Нажмите клавишу или кнопку (Esc — отмена)",
        .Move_Stick = "Двиньте стик или мышь (Esc — отмена)",
        .Sample = "Съешь же ещё этих мягких французских булок",
        .Local_Play = "Локальная игра", .Split_Screen = "Разделённый экран", .Auto = "Авто", .Top_Bottom = "Сверху / снизу",
        .Side_By_Side = "Рядом", .Player = "Игрок", .Solo = "Один", .Rumble = "Вибрация", .Rumble_Strength = "Сила вибрации",
        .Touch_Controls = "Сенсорное управление", .Calibrate = "Калибровка задержки",
    },
    .Greek = {
        .Play = "Παιχνίδι", .Settings = "Ρυθμίσεις", .Controls = "Χειριστήρια", .Quit = "Έξοδος",
        .Resume = "Συνέχεια", .Title = "Αρχική", .Paused = "Παύση",
        .Master_Volume = "Γενική ένταση", .Music = "Μουσική", .Effects = "Εφέ", .Fullscreen = "Πλήρης οθόνη",
        .Quality = "Ποιότητα", .Language = "Γλώσσα", .Text_Sample = "Δείγμα κειμένου",
        .Back = "Πίσω", .Reset_Defaults = "Επαναφορά", .Play_Again = "Ξανά",
        .On = "Ναι", .Off = "Όχι",
        .Choose = "για επιλογή", .Pauses_In_Game = "παύση στο παιχνίδι",
        .Press_Key = "Πατήστε ένα πλήκτρο ή κουμπί (Esc ακύρωση)",
        .Move_Stick = "Κινήστε έναν μοχλό ή το ποντίκι (Esc ακύρωση)",
        .Sample = "Ξεσκεπάζω την ψυχοφθόρα βδελυγμία",
        .Local_Play = "Τοπικό πολλαπλών παικτών", .Split_Screen = "Διαιρεμένη οθόνη", .Auto = "Αυτόματο", .Top_Bottom = "Πάνω / κάτω",
        .Side_By_Side = "Δίπλα δίπλα", .Player = "Παίκτης", .Solo = "Μόνος", .Rumble = "Δόνηση", .Rumble_Strength = "Ένταση δόνησης",
        .Touch_Controls = "Χειρισμός αφής", .Calibrate = "Βαθμονόμηση χρονισμού",
    },
    .Czech = {
        .Play = "Hrát", .Settings = "Nastavení", .Controls = "Ovládání", .Quit = "Konec",
        .Resume = "Pokračovat", .Title = "Hlavní nabídka", .Paused = "Pozastaveno",
        .Master_Volume = "Celková hlasitost", .Music = "Hudba", .Effects = "Efekty", .Fullscreen = "Celá obrazovka",
        .Quality = "Kvalita", .Language = "Jazyk", .Text_Sample = "Ukázka textu",
        .Back = "Zpět", .Reset_Defaults = "Obnovit výchozí", .Play_Again = "Znovu",
        .On = "Zap.", .Off = "Vyp.",
        .Choose = "vybírá", .Pauses_In_Game = "pozastaví hru",
        .Press_Key = "Stiskněte klávesu nebo tlačítko (Esc ruší)",
        .Move_Stick = "Pohněte páčkou nebo myší (Esc ruší)",
        .Sample = "Příliš žluťoučký kůň úpěl ďábelské ódy",
        .Local_Play = "Místní hra více hráčů", .Split_Screen = "Rozdělená obrazovka", .Auto = "Auto", .Top_Bottom = "Nad sebou",
        .Side_By_Side = "Vedle sebe", .Player = "Hráč", .Solo = "Sólo", .Rumble = "Vibrace", .Rumble_Strength = "Síla vibrací",
        .Touch_Controls = "Dotykové ovládání", .Calibrate = "Kalibrace načasování",
    },
}

game_text :: proc "contextless" (lang: Game_Lang, key: Game_Text_Key) -> string {
    return GAME_TEXT[lang][key]
}

game_lang_from_key :: proc(key: string) -> (lang: Game_Lang, ok: bool) {
    for k, l in GAME_LANG_KEYS { if k == key { return l, true } }
    return .English, false
}
