#import "LyricsSettingsController.h"
#import "../LyricsShared.h"
#import "../Headers/Localization.h"

// Translate-target language list. The device no longer TYPES a code; it
// picks from this list in an action sheet (the old UITextField row accepted
// anything, including typos the server then had to guess at). Stored value
// is the server-side code ("zh-TW"); "auto" = follow the device language;
// empty means the same as "auto" and is kept out of the dict entirely.
// The table is code -> native name: a language's name in itself is the one
// label every reader recognises regardless of the UI language.
static NSArray<NSString *> *YTMULangOptionCodes(void) {
    static NSArray<NSString *> *codes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        codes = @[@"auto", @"zh-TW", @"zh-CN", @"en", @"ja", @"ko",
                  @"es", @"de", @"fr", @"pt", @"ru", @"vi", @"th"];
    });
    return codes;
}

static NSString *YTMULangNativeName(NSString *code) {
    if (!code.length || [code isEqualToString:@"auto"]) return nil;
    static NSDictionary<NSString *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{ @"zh-TW": @"中文(台灣)",
                   @"zh-CN": @"中文(简体)",
                   @"en": @"English",
                   @"ja": @"日本語",
                   @"ko": @"한국어",
                   @"es": @"Español",
                   @"de": @"Deutsch",
                   @"fr": @"Français",
                   @"pt": @"Português",
                   @"ru": @"Русский",
                   @"vi": @"Tiếng Việt",
                   @"th": @"ไทย" };
    });
    NSString *n = names[code];
    return n ?: code;
}

// Lightweight progress overlay for the cache sync feature. UIAlertController
// doesn't officially support adding a UIProgressView, so this is a small
// dedicated card instead of hacking subviews into an alert.
@interface YTMUSyncProgressOverlay : UIView
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *itemLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, copy) void (^onCancel)(void);
@end

@implementation YTMUSyncProgressOverlay

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];

        UIView *card = [[UIView alloc] init];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        card.layer.cornerRadius = 14;
        card.layer.masksToBounds = YES;
        [self addSubview:card];

        self.titleLabel = [[UILabel alloc] init];
        self.titleLabel.font = [UIFont boldSystemFontOfSize:16];
        self.titleLabel.textColor = [UIColor labelColor];
        self.titleLabel.textAlignment = NSTextAlignmentCenter;
        self.titleLabel.text = LOC(@"SYNC_TITLE");

        self.itemLabel = [[UILabel alloc] init];
        self.itemLabel.font = [UIFont systemFontOfSize:13];
        self.itemLabel.textColor = [UIColor secondaryLabelColor];
        self.itemLabel.textAlignment = NSTextAlignmentCenter;
        self.itemLabel.numberOfLines = 1;
        self.itemLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        self.itemLabel.text = LOC(@"SYNC_CHECKING");

        self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        self.progressView.progress = 0.0;

        self.countLabel = [[UILabel alloc] init];
        self.countLabel.font = [UIFont systemFontOfSize:12];
        self.countLabel.textColor = [UIColor tertiaryLabelColor];
        self.countLabel.textAlignment = NSTextAlignmentCenter;

        UIButton *cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [cancelButton setTitle:LOC(@"CANCEL") forState:UIControlStateNormal];
        cancelButton.titleLabel.font = [UIFont systemFontOfSize:14];
        [cancelButton addTarget:self action:@selector(ytmu_cancelTapped) forControlEvents:UIControlEventTouchUpInside];

        for (UIView *v in @[self.titleLabel, self.itemLabel, self.progressView, self.countLabel, cancelButton]) {
            v.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:v];
        }

        [NSLayoutConstraint activateConstraints:@[
            [card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [card.widthAnchor constraintEqualToConstant:280],

            [self.titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
            [self.titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [self.titleLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

            [self.itemLabel.topAnchor constraintEqualToAnchor:self.titleLabel.bottomAnchor constant:10],
            [self.itemLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [self.itemLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

            [self.progressView.topAnchor constraintEqualToAnchor:self.itemLabel.bottomAnchor constant:14],
            [self.progressView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [self.progressView.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

            [self.countLabel.topAnchor constraintEqualToAnchor:self.progressView.bottomAnchor constant:8],
            [self.countLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [self.countLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

            [cancelButton.topAnchor constraintEqualToAnchor:self.countLabel.bottomAnchor constant:12],
            [cancelButton.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
            [cancelButton.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
        ]];
    }
    return self;
}

- (void)ytmu_cancelTapped {
    if (self.onCancel) self.onCancel();
}

- (void)dismissAnimated {
    [UIView animateWithDuration:0.2 animations:^{
        self.alpha = 0.0;
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
    }];
}

@end

@interface LyricsSettingsController ()
@property (nonatomic, strong) NSArray *previewLyrics;
@end

@implementation LyricsSettingsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LOC(@"LYRICS_PAGE_TITLE");
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.view addSubview:self.tableView];
    [NSLayoutConstraint activateConstraints:@[
        [self.tableView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
    if (!d[@"lyricsCacheEnabled"]) d[@"lyricsCacheEnabled"] = @YES;
    if (!d[@"lyricsCacheMaxCount"]) d[@"lyricsCacheMaxCount"] = @200;
    if (!d[@"lyricsCacheMaxSizeMB"]) d[@"lyricsCacheMaxSizeMB"] = @50;
    if (!d[@"lyricsAlwaysOn"]) d[@"lyricsAlwaysOn"] = @YES;
    if (!d[@"lyricsFullscreenAutoOpen"]) d[@"lyricsFullscreenAutoOpen"] = @YES;
    if (!d[@"sendLyricsScreenshotDebug"]) d[@"sendLyricsScreenshotDebug"] = @NO;
    if (!d[@"sendDebugLogsToServer"]) d[@"sendDebugLogsToServer"] = @NO;
    if (!d[@"debugLogLevel"]) d[@"debugLogLevel"] = @0;
    if (!d[@"lyricsFpsMeter"]) d[@"lyricsFpsMeter"] = @YES;
    if (!d[@"lyricsPrecacheQueue"]) d[@"lyricsPrecacheQueue"] = @YES;
    if (!d[@"lyricsAutoUpdate"]) d[@"lyricsAutoUpdate"] = @YES;
    if (!d[@"lyricsAutoSync"]) d[@"lyricsAutoSync"] = @YES;
    if (!d[@"lyricsStreamTranslate"]) d[@"lyricsStreamTranslate"] = @YES;
    if (!d[@"lyricsApiEndpoint"]) d[@"lyricsApiEndpoint"] = @"https://ytmtranslate.chiuhuang.dev";
    // lyricsTargetLang deliberately NOT seeded: unset now means "auto" --
    // follow the device language (YTMUTargetLang resolves it). The old
    // zh-TW default pinned every language onto Chinese.
    if (!d[@"lyricsAutoZhConvert"]) d[@"lyricsAutoZhConvert"] = @YES;
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
    [self loadPreview];
}

- (void)loadPreview {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"YTMU_LyricsCache"];
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    if (files.count == 0) {
        self.previewLyrics = @[@{@"text": LOC(@"PREVIEW_EMPTY_TITLE"), @"translated": LOC(@"PREVIEW_EMPTY_PLAY")}];
        return;
    }
    // pick most recent
    NSString *latest = nil;
    NSDate *latestDate = [NSDate distantPast];
    for (NSString *f in files) {
        NSString *fp = [dir stringByAppendingPathComponent:f];
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:fp error:nil];
        NSDate *mod = attr[NSFileModificationDate];
        if ([mod compare:latestDate] == NSOrderedDescending) {
            latestDate = mod;
            latest = fp;
        }
    }
    if (latest) {
        NSData *data = [NSData dataWithContentsOfFile:latest];
        NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *ly = dict[@"lyrics"];
        if ([ly count] > 20) ly = [ly subarrayWithRange:NSMakeRange(0, 20)];
        self.previewLyrics = ly;
        if (!self.previewLyrics.count) self.previewLyrics = @[@{@"text": LOC(@"PREVIEW_EMPTY_FILE")}];
    }
}

- (NSDictionary *)cacheStats {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"YTMU_LyricsCache"];
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    unsigned long long total = 0;
    for (NSString *f in files) {
        NSString *fp = [dir stringByAppendingPathComponent:f];
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:fp error:nil];
        total += [attr fileSize];
    }
    return @{@"count": @(files.count), @"size": @(total)};
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 6; }

// Data-driven layout for section 0. The row count and the row contents both
// come from here, so they cannot drift apart the way the old parallel icon
// array + `if (idx > 6) idx -= 1;` offset hack could. A descriptor with an
// empty "key" renders the typewriter slider row instead of a switch, and an
// optional "defaultOn" flag makes the switch render ON when the pref is
// absent.
// The debug rows (Send debug to server / Log level / Send screenshot debug
// data) live on the Debug page now.
- (NSArray *)displaySectionRows {
    return @[
        @{@"title": LOC(@"LYRICS_ALWAYS_ON"), @"desc": LOC(@"LYRICS_ALWAYS_ON_DESC"), @"icon": @"quote.bubble", @"key": @"lyricsAlwaysOn"},
        @{@"title": LOC(@"LYRICS_CLIENT_CACHE"), @"desc": LOC(@"LYRICS_CLIENT_CACHE_DESC"), @"icon": @"internaldrive", @"key": @"lyricsCacheEnabled"},
        @{@"title": LOC(@"LYRICS_SELECTABLE"), @"desc": LOC(@"LYRICS_SELECTABLE_DESC"), @"icon": @"textformat.abc", @"key": @"selectableLyrics"},
        @{@"title": LOC(@"LYRICS_FPS_METER"), @"desc": LOC(@"LYRICS_FPS_METER_DESC"), @"icon": @"speedometer", @"key": @"lyricsFpsMeter"},
        @{@"title": LOC(@"LYRICS_PRECACHE"), @"desc": LOC(@"LYRICS_PRECACHE_DESC"), @"icon": @"arrow.triangle.2.circlepath", @"key": @"lyricsPrecacheQueue"},
        @{@"title": LOC(@"LYRICS_AUTO_UPDATE"), @"desc": LOC(@"LYRICS_AUTO_UPDATE_DESC"), @"icon": @"arrow.2.circlepath", @"key": @"lyricsAutoUpdate"},
        @{@"title": LOC(@"AUTO_SYNC_TITLE"), @"desc": LOC(@"AUTO_SYNC_DESC"), @"icon": @"antenna.radiowaves.left.and.right", @"key": @"lyricsAutoSync"},
        // "iphone" is SF Symbols 1 (iOS 13), so the row never renders a blank
        // icon on the oldest supported device. defaultOn covers a user who has
        // never opened this page (and so was never seeded in viewDidLoad);
        // LyricsSheet.x reads the same key as YTMULyricsPreference(..., YES).
        @{@"title": LOC(@"LYRICS_FULLSCREEN"), @"desc": LOC(@"LYRICS_FULLSCREEN_DESC"), @"icon": @"iphone", @"key": @"lyricsFullscreenAutoOpen", @"defaultOn": @YES},
        // Duet display: three-way, not a switch. The two ways of showing who
        // sings a line are BOTH wanted -- align (second voice right, shared line
        // centred) and label (a "Singer 2" marker above the line on each change)
        // -- so it is a segmented control, not an on/off. Source/LyricsSheet.x
        // reads the same key as YTMUDuetDisplayMode() and defaults to align.
        @{@"title": @"Lyrics Style", @"desc": @"Vitrine (Apple Music-referencing Spotify mod) / Apple Music / Braccato lyric rendering", @"icon": @"textformat.size", @"key": @"", @"lyricsStyle": @YES},
        @{@"title": LOC(@"LYRICS_DUET"), @"desc": LOC(@"LYRICS_DUET_DESC"), @"icon": @"person.2.fill", @"key": @"", @"duetDisplay": @YES},
        // Pinyin / romanization. Off by default and NOT defaultOn: the payload
        // carries a reading for most CJK tracks, so leaving it on would print a
        // fourth line under every row of a wbw line. Source/LyricsSheet.x reads
        // the same key as YTMULyricsShowRomanization(), which defaults NO.
        @{@"title": LOC(@"LYRICS_PINYIN"), @"desc": LOC(@"LYRICS_PINYIN_DESC"), @"icon": @"character.book.closed", @"key": @"lyricsShowRomanization"},
        @{@"title": LOC(@"TYPEWRITER"), @"desc": LOC(@"TYPEWRITER_DESC"), @"icon": @"keyboard", @"key": @""}
    ];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return (NSInteger)[self displaySectionRows].count;
    if (section == 1) return 4;
    if (section == 2) return 3;
    if (section == 3) return (NSInteger)self.previewLyrics.count + 1;
    if (section == 4) return 5;
    if (section == 5) return 1;
    return 0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return LOC(@"SEC_DISPLAY");
    if (section == 1) return LOC(@"LYRICS_ENGINE");
    if (section == 2) return LOC(@"SEC_CACHE");
    if (section == 3) return LOC(@"SEC_PREVIEW");
    if (section == 4) return LOC(@"SEC_ACTIONS");
    if (section == 5) return LOC(@"SEC_OFFSET");
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return LOC(@"FOOTER_DISPLAY");
    if (section == 1) return LOC(@"LYRICS_ENGINE_FOOTER");
    if (section == 2) return LOC(@"FOOTER_CACHE");
    if (section == 3) return LOC(@"FOOTER_PREVIEW");
    if (section == 4) return LOC(@"FOOTER_ACTIONS");
    if (section == 5) return LOC(@"FOOTER_OFFSET");
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    else {
        // Full reset: recycled cells otherwise leak icons, colors and fonts
        // from other rows (e.g. random icons on lyric preview rows).
        for (UIView *v in cell.contentView.subviews) [v removeFromSuperview];
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.backgroundColor = nil;
        cell.textLabel.textColor = nil;
        cell.textLabel.font = nil;
        cell.textLabel.numberOfLines = 1;
        cell.detailTextLabel.textColor = nil;
        cell.detailTextLabel.font = nil;
        cell.imageView.image = nil;
    }
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

    if (indexPath.section == 0) {
        NSArray *rows = [self displaySectionRows];
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)rows.count) return cell;
        NSDictionary *it = rows[indexPath.row];
        cell.textLabel.text = it[@"title"];
        cell.detailTextLabel.text = it[@"desc"];
        cell.imageView.image = [UIImage systemImageNamed:it[@"icon"]];
        NSString *key = it[@"key"];
        if ([it[@"lyricsStyle"] boolValue]) {
            NSDictionary *prefs = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
            id v = prefs[@"lyricsStyle"];
            NSInteger mode = [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 2;
            if (mode < 0 || mode > 2) mode = 2;
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[
                @"Vitrine", @"Apple", @"Braccato"
            ]];
            seg.frame = CGRectMake(0, 0, 230, 30);
            seg.selectedSegmentIndex = mode;
            seg.accessibilityIdentifier = @"lyricsStyle";
            seg.apportionsSegmentWidthsByContent = YES;
            [seg addTarget:self action:@selector(lyricsStyleChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = seg;
            return cell;
        }
        if ([it[@"duetDisplay"] boolValue]) {
            // Three segments, read straight from the pref. Absent key = align,
            // matching YTMUDuetDisplayMode()'s default, and anything out of
            // 0...2 falls back to align rather than leaving the control on a
            // segment that does nothing.
            NSDictionary *prefs = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
            NSInteger mode = [prefs[@"lyricsDuetDisplay"] integerValue];
            if (mode < 0 || mode > 2) mode = 1;
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[
                LOC(@"LYRICS_DUET_OFF"), LOC(@"LYRICS_DUET_ALIGN"), LOC(@"LYRICS_DUET_LABEL")
            ]];
            seg.frame = CGRectMake(0, 0, 210, 30);
            seg.selectedSegmentIndex = (NSInteger)mode;
            seg.accessibilityIdentifier = @"lyricsDuetDisplay";
            seg.apportionsSegmentWidthsByContent = YES;
            [seg addTarget:self action:@selector(duetDisplayChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = seg;
            return cell;
        }
        if (!key.length) {
            // Typewriter speed: slider + live "<n> cps" readout. 0 turns the
            // reveal off (see LyricsStream.x, which bails on cps <= 0).
            // The readout shows the effective speed even when a hand-edited
            // pref is above the slider's range; the thumb just pins to max.
            double cps = YTMUTypewriterCPS();
            if (cps < 0.0) cps = 0.0;
            double sliderCps = MIN(cps, 120.0);
            UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 150, 32)];
            slider.minimumValue = 0.0;
            slider.maximumValue = 120.0;
            slider.value = (float)sliderCps;
            slider.continuous = YES;
            slider.accessibilityIdentifier = @"lyricsTypewriterCPS";
            [slider addTarget:self action:@selector(typewriterSliderChanged:) forControlEvents:UIControlEventValueChanged];
            UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(154, 0, 52, 32)];
            value.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
            value.textColor = [UIColor secondaryLabelColor];
            value.textAlignment = NSTextAlignmentRight;
            value.adjustsFontSizeToFitWidth = YES;
            value.minimumFontSize = 9;
            value.text = [NSString stringWithFormat:@"%ld cps", (long)lround(cps)];
            UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 210, 32)];
            [box addSubview:slider];
            [box addSubview:value];
            cell.accessoryView = box;
            return cell;
        }
        UISwitch *sw = [[UISwitch alloc] init];
        sw.accessibilityIdentifier = key;
        // A descriptor that carries "defaultOn" renders ON for a user who
        // never flipped it (absent key -> that default). Descriptors without
        // the field keep the plain absent-key-is-off behaviour.
        sw.on = dict[key] ? [dict[key] boolValue] : [it[@"defaultOn"] boolValue];
        [sw addTarget:self action:@selector(toggleSwitch:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }
    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            cell.textLabel.text = LOC(@"LYRICS_API");
            cell.detailTextLabel.text = LOC(@"LYRICS_API_DESC");
            UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 200, 32)];
            tf.text = dict[@"lyricsApiEndpoint"] ?: @"https://ytmtranslate.chiuhuang.dev";
            tf.borderStyle = UITextBorderStyleRoundedRect;
            tf.keyboardType = UIKeyboardTypeURL;
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
            tf.textAlignment = NSTextAlignmentRight;
            tf.adjustsFontSizeToFitWidth = YES;
            tf.minimumFontSize = 11;
            tf.accessibilityIdentifier = @"lyricsApiEndpoint";
            tf.delegate = self;
            tf.inputAccessoryView = [self KBToolbar:tf];
            cell.accessoryView = tf;
            cell.imageView.image = [UIImage systemImageNamed:@"server.rack"];
            return cell;
        }
        if (indexPath.row == 1) {
            cell.textLabel.text = LOC(@"LYRICS_TRANSLATE_TO");
            // Choice row, not a text field: tapping opens the language sheet
            // (didSelectRowAtIndexPath). The stored value is a code, the
            // display is the language's own name; "auto" resolves against
            // the device so the row shows what is actually in use.
            NSString *chosen = dict[@"lyricsTargetLang"] ?: @"auto";
            cell.detailTextLabel.text = ([chosen isEqualToString:@"auto"])
                ? [NSString stringWithFormat:@"%@ · %@",
                   LOC(@"LANG_AUTO"), YTMUTargetLang()]
                : YTMULangNativeName(chosen);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.imageView.image = [UIImage systemImageNamed:@"character.book.closed"];
            return cell;
        }
        if (indexPath.row == 2) {
            cell.textLabel.text = LOC(@"LYRICS_ZH_AUTO");
            cell.detailTextLabel.text = LOC(@"LYRICS_ZH_AUTO_DESC");
            cell.imageView.image = [UIImage systemImageNamed:@"textformat.alt"];
            UISwitch *sw = [[UISwitch alloc] init];
            sw.accessibilityIdentifier = @"lyricsAutoZhConvert";
            sw.on = [dict[@"lyricsAutoZhConvert"] boolValue];
            [sw addTarget:self action:@selector(toggleSwitch:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            return cell;
        }
        if (indexPath.row == 3) {
            // Streamed translation: the server pushes each line as the model
            // writes it. Defaults to on, same as YTMULyricsStreamTranslateEnabled().
            cell.textLabel.text = LOC(@"STREAM_TRANSLATE");
            cell.detailTextLabel.text = LOC(@"STREAM_TRANSLATE_DESC");
            // `waveform` is SF Symbols 1 (iOS 13), unlike waveform.path.ecg.
            cell.imageView.image = [UIImage systemImageNamed:@"waveform"];
            UISwitch *sw = [[UISwitch alloc] init];
            sw.accessibilityIdentifier = @"lyricsStreamTranslate";
            sw.on = dict[@"lyricsStreamTranslate"] ? [dict[@"lyricsStreamTranslate"] boolValue] : YES;
            [sw addTarget:self action:@selector(toggleSwitch:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            return cell;
        }
    }
    if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            cell.textLabel.text = LOC(@"LYRICS_CACHE_MAX");
            cell.detailTextLabel.text = LOC(@"LYRICS_CACHE_MAX_DESC");
            UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 80, 32)];
            tf.text = [NSString stringWithFormat:@"%@", dict[@"lyricsCacheMaxCount"] ?: @200];
            tf.borderStyle = UITextBorderStyleRoundedRect;
            tf.keyboardType = UIKeyboardTypeNumberPad;
            tf.textAlignment = NSTextAlignmentRight;
            tf.accessibilityIdentifier = @"lyricsCacheMaxCount";
            tf.delegate = self;
            tf.inputAccessoryView = [self KBToolbar:tf];
            cell.accessoryView = tf;
            cell.imageView.image = [UIImage systemImageNamed:@"number"];
            return cell;
        }
        if (indexPath.row == 1) {
            cell.textLabel.text = LOC(@"LYRICS_CACHE_SIZE");
            cell.detailTextLabel.text = LOC(@"LYRICS_CACHE_SIZE_DESC");
            UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 80, 32)];
            tf.text = [NSString stringWithFormat:@"%@", dict[@"lyricsCacheMaxSizeMB"] ?: @50];
            tf.borderStyle = UITextBorderStyleRoundedRect;
            tf.keyboardType = UIKeyboardTypeNumberPad;
            tf.textAlignment = NSTextAlignmentRight;
            tf.accessibilityIdentifier = @"lyricsCacheMaxSizeMB";
            tf.delegate = self;
            tf.inputAccessoryView = [self KBToolbar:tf];
            cell.accessoryView = tf;
            cell.imageView.image = [UIImage systemImageNamed:@"externaldrive"];
            return cell;
        }
        if (indexPath.row == 2) {
            NSDictionary *stats = [self cacheStats];
            cell.textLabel.text = LOC(@"LYRICS_CACHE_USAGE");
            unsigned long long sz = [stats[@"size"] unsignedLongLongValue];
            NSString *szStr = [NSByteCountFormatter stringFromByteCount:sz countStyle:NSByteCountFormatterCountStyleFile];
            cell.detailTextLabel.text = [NSString stringWithFormat:LOC(@"CACHE_USAGE_FMT"), stats[@"count"], szStr];
            cell.imageView.image = [UIImage systemImageNamed:@"chart.bar.doc.horizontal"];
            cell.accessoryType = UITableViewCellAccessoryNone;
            return cell;
        }
    }
    if (indexPath.section == 3) {
        if (indexPath.row == 0) {
            cell.textLabel.text = LOC(@"LYRICS_REFRESH_PREVIEW");
            cell.textLabel.textColor = [UIColor systemBlueColor];
            cell.imageView.image = [UIImage systemImageNamed:@"eye"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        NSDictionary *line = self.previewLyrics[indexPath.row - 1];
        cell.textLabel.text = line[@"text"] ?: @"";
        cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.text = line[@"translated"] ?: @"";
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        return cell;
    }
    if (indexPath.section == 4) {
        if (indexPath.row == 0) {
            cell.textLabel.text = LOC(@"LYRICS_CLEAR_CACHE");
            cell.textLabel.textColor = [UIColor systemRedColor];
            cell.imageView.image = [UIImage systemImageNamed:@"trash"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        if (indexPath.row == 1) {
            cell.textLabel.text = LOC(@"LYRICS_ENFORCE");
            cell.textLabel.textColor = [UIColor systemOrangeColor];
            cell.imageView.image = [UIImage systemImageNamed:@"hammer"];
            return cell;
        }
        if (indexPath.row == 2) {
            cell.textLabel.text = LOC(@"LYRICS_SYNC_SERVER");
            cell.detailTextLabel.text = LOC(@"LYRICS_SYNC_SERVER_DESC");
            cell.textLabel.textColor = [UIColor systemBlueColor];
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        if (indexPath.row == 3) {
            cell.textLabel.text = LOC(@"LYRICS_SYNC_BATCH");
            cell.detailTextLabel.text = LOC(@"LYRICS_SYNC_BATCH_DESC");
            cell.textLabel.textColor = [UIColor systemBlueColor];
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.2.squarepath"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        if (indexPath.row == 4) {
            cell.textLabel.text = LOC(@"LYRICS_SYNC_PLAYLIST");
            cell.detailTextLabel.text = LOC(@"LYRICS_SYNC_PLAYLIST_DESC");
            cell.textLabel.textColor = [UIColor systemPurpleColor];
            cell.imageView.image = [UIImage systemImageNamed:@"music.note.list"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
    }
    if (indexPath.section == 5) {
        cell.textLabel.text = LOC(@"LYRICS_OFFSET_CURRENT");
        NSString *vid = g_currentVideoID ?: @"";
        double manual = YTMULyricsManualOffsetForVideoID(vid);
        double autoOffset = YTMULyricsSponsorOffsetForVideoID(vid);
        if (fabs(autoOffset) >= 0.05) {
            cell.detailTextLabel.text = [NSString stringWithFormat:LOC(@"LYRICS_OFFSET_SKIPPED"), autoOffset];
        } else {
            cell.detailTextLabel.text = LOC(@"LYRICS_OFFSET_ADJUST");
        }
        cell.imageView.image = [UIImage systemImageNamed:@"clock.arrow.circlepath"];
        UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 80, 32)];
        tf.text = [NSString stringWithFormat:@"%.1f", manual];
        tf.borderStyle = UITextBorderStyleRoundedRect;
        tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        tf.textAlignment = NSTextAlignmentRight;
        tf.accessibilityIdentifier = [NSString stringWithFormat:@"lyricsOffset_%@", vid];
        tf.delegate = self;
        tf.inputAccessoryView = [self KBToolbar:tf];
        cell.accessoryView = tf;
        return cell;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1 && indexPath.row == 1) {
        [self showLanguageChooserAtIndexPath:indexPath];
        return;
    }
    if (indexPath.section == 3 && indexPath.row == 0) {
        [self loadPreview];
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:3] withRowAnimation:UITableViewRowAnimationAutomatic];
        return;
    }
    if (indexPath.section == 4 && indexPath.row == 0) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"ALERT_CLEAR_TITLE") message:LOC(@"ALERT_CLEAR_MSG") preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:LOC(@"ALERT_CLEAR_OK") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *act){
            NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"YTMU_LyricsCache"];
            [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUClearMemoryCache" object:nil];
            [self loadPreview];
            [self.tableView reloadData];
        }]];
        [self presentViewController:a animated:YES completion:nil];
    }
    if (indexPath.section == 4 && indexPath.row == 1) {
        // enforce limits by touching a save with nil to trigger cleanup - or manually
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"YTMU_LyricsCache"];
        NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
        // trigger save logic by removing oldest until under limits
        NSDictionary *stats = [self cacheStats];
        UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"ALERT_ENFORCED_TITLE") message:[NSString stringWithFormat:LOC(@"ALERT_ENFORCED_MSG"), (unsigned long)files.count, [NSByteCountFormatter stringFromByteCount:[stats[@"size"] unsignedLongLongValue] countStyle:NSByteCountFormatterCountStyleFile]] preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:LOC(@"YES") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];
    }
    if (indexPath.section == 4 && indexPath.row == 2) {
        [self startCacheSync];
    }
    if (indexPath.section == 4 && indexPath.row == 3) {
        [self startBatchSync];
    }
    if (indexPath.section == 4 && indexPath.row == 4) {
        [self startPlaylistSync];
    }
}

- (void)toggleSwitch:(UISwitch *)sender {
    NSString *key = sender.accessibilityIdentifier;
    if (!key.length) return;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
    d[key] = @(sender.isOn);
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
}

// Language chooser: an action sheet over the shared option list. Stored
// value is the server code ("auto" travels as the literal string; YTMUTarget
// Lang() treats "auto" and unset the same). Nothing is typed by hand, so a
// bad value can no longer leave the sheet. The bullet marks the current
// choice; the change lands on the next lyrics fetch (no live refetch from
// here -- the sheet holds no handle for one and would only duplicate the
// in-flight race).
- (void)showLanguageChooserAtIndexPath:(NSIndexPath *)indexPath {
    NSString *current = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"][@"lyricsTargetLang"];
    if (![current isKindOfClass:[NSString class]] || !current.length) current = @"auto";
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:LOC(@"LYRICS_TRANSLATE_TO")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *code in YTMULangOptionCodes()) {
        NSString *title = [code isEqualToString:@"auto"]
            ? [NSString stringWithFormat:@"%@ · %@", LOC(@"LANG_AUTO"), YTMUTargetLang()]
            : YTMULangNativeName(code);
        if ([code isEqualToString:current]) title = [@"• " stringByAppendingString:title];
        UIAlertAction *act = [UIAlertAction actionWithTitle:title
                                                      style:UIAlertActionStyleDefault
                                                    handler:^void(UIAlertAction *a){
            NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
            d[@"lyricsTargetLang"] = code;
            [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
            // The engine section carries the language context rows
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationAutomatic];
        }];
        [sheet addAction:act];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.tableView;
    sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    [self presentViewController:sheet animated:YES completion:nil];
}

// Typewriter reveal speed. The lyric tick reads this every frame, so the
// value is written to the prefs AND pushed into the cached copy via
// YTMUTypewriterCPSSet() -- no respring needed to see the new speed.
- (void)typewriterSliderChanged:(UISlider *)sender {
    double cps = round((double)sender.value);
    if (cps < 0.0) cps = 0.0;
    if (cps > 120.0) cps = 120.0;
    sender.value = (float)cps;
    for (UIView *sub in sender.superview.subviews) {
        if ([sub isKindOfClass:[UILabel class]]) {
            ((UILabel *)sub).text = [NSString stringWithFormat:@"%ld cps", (long)cps];
            break;
        }
    }
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
    d[@"lyricsTypewriterCPS"] = @(cps);
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
    YTMUTypewriterCPSSet(cps);
}

// Duet display mode: 0 off, 1 align, 2 label. LyricsSheet.x re-reads it on the
// next NSUserDefaultsDidChangeNotification.
//
// There is deliberately NO "reload the open sheet" call here: there is no
// handle on the presented sheet from this controller, and inventing one is worse
// than not having it. The change still lands without a rebuild --
// -configureCell runs on every activation change and every scroll, so every
// visible row recomputes its own marker or alignment within a moment of the
// flip, and a row that was showing a marker drops it on the next pass.
- (void)lyricsStyleChanged:(UISegmentedControl *)sender {
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
    d[@"lyricsStyle"] = @(sender.selectedSegmentIndex);
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
}

- (void)duetDisplayChanged:(UISegmentedControl *)sender {
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
    d[@"lyricsDuetDisplay"] = @(sender.selectedSegmentIndex);
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
}

#pragma mark - Sync cache from server
//
// Pulls the list of songs the server has already fetched+translated
// (GET /api/cache/list) and, for anything not already sitting in the local
// on-device cache, fetches it via the normal GET /api/lyrics path with
// force=0. Because the server already has it cached, that call returns
// straight from disk on the server side too -- this never re-runs
// translation, it's just copying already-done work down to the device.

- (NSString *)ytmu_apiBase {
    NSDictionary *s = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    NSString *base = s[@"lyricsApiEndpoint"];
    if (![base isKindOfClass:[NSString class]] || !base.length) return @"https://ytmtranslate.chiuhuang.dev";
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    return base;
}

- (NSString *)ytmu_targetLang {
    NSDictionary *s = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    NSString *lang = s[@"lyricsTargetLang"];
    return ([lang isKindOfClass:[NSString class]] && lang.length) ? lang : @"zh-TW";
}

- (NSString *)ytmu_cachePathForVideoID:(NSString *)vid {
    if (!vid.length) return nil;
    // vid comes from the (user-configurable) server's response, so validate
    // it against an allowlist rather than just stripping "/" -- this is the
    // local on-device cache directory and it must never be escapable via a
    // crafted video_id, regardless of what server the user points this at.
    static NSCharacterSet *disallowed = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
        [allowed addCharactersInString:@"_-"];
        disallowed = [allowed invertedSet];
    });
    if ([vid rangeOfCharacterFromSet:disallowed].location != NSNotFound) return nil;
    if (vid.length > 64) return nil;
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"YTMU_LyricsCache"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [[dir stringByAppendingPathComponent:vid] stringByAppendingPathExtension:@"json"];
}

- (void)startCacheSync {
    NSString *base = [self ytmu_apiBase];
    NSString *lang = [self ytmu_targetLang];
    NSString *listURLStr = [NSString stringWithFormat:@"%@/api/cache/list?lang=%@&limit=500", base,
                             [lang stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]]];
    NSURL *listURL = [NSURL URLWithString:listURLStr];
    if (!listURL) return;

    YTMUSyncProgressOverlay *overlay = [[YTMUSyncProgressOverlay alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.alpha = 0.0;
    [self.view addSubview:overlay];
    [UIView animateWithDuration:0.15 animations:^{ overlay.alpha = 1.0; }];

    __block BOOL cancelled = NO;
    __block NSOperationQueue *syncQueue = nil;
    __weak YTMUSyncProgressOverlay *weakOverlay = overlay;
    overlay.onCancel = ^{
        cancelled = YES;
        [syncQueue cancelAllOperations];
        [weakOverlay dismissAnimated];
    };

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *listTask = [[NSURLSession sharedSession] dataTaskWithURL:listURL
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSArray *items = nil;
        if (data && !error) {
            NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([root isKindOfClass:[NSDictionary class]]) items = root[@"items"];
        }
        if (cancelled) return;
        if (![items isKindOfClass:[NSArray class]]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [overlay dismissAnimated];
                UIAlertController *fail = [UIAlertController alertControllerWithTitle:LOC(@"SYNC_FAILED")
                    message:error ? error.localizedDescription : LOC(@"SYNC_NO_LIST")
                    preferredStyle:UIAlertControllerStyleAlert];
                [fail addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:fail animated:YES completion:nil];
            });
            return;
        }

        // Skip anything already sitting in the local cache -- only download the gap.
        // Also skip anything whose video_id doesn't pass the path-safety check
        // (nil path), rather than treating "no path" as "not cached yet".
        NSMutableArray *toFetch = [NSMutableArray array]; // array of {video_id, display}
        for (NSDictionary *item in items) {
            NSString *vid = item[@"video_id"];
            if (![vid isKindOfClass:[NSString class]] || !vid.length) continue;
            NSString *path = [weakSelf ytmu_cachePathForVideoID:vid];
            if (!path) continue;
            if ([[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
            NSString *song = [item[@"song"] isKindOfClass:[NSString class]] ? item[@"song"] : @"";
            NSString *artist = [item[@"artist"] isKindOfClass:[NSString class]] ? item[@"artist"] : @"";
            NSString *display = song.length ? (artist.length ? [NSString stringWithFormat:@"%@ — %@", song, artist] : song) : vid;
            [toFetch addObject:@{@"video_id": vid, @"display": display}];
        }

        if (toFetch.count == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [overlay dismissAnimated];
                UIAlertController *done = [UIAlertController alertControllerWithTitle:LOC(@"SYNC_UP_TO_DATE")
                    message:[NSString stringWithFormat:LOC(@"SYNC_UP_TO_DATE_MSG"), (unsigned long)items.count, lang]
                    preferredStyle:UIAlertControllerStyleAlert];
                [done addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:done animated:YES completion:nil];
            });
            return;
        }

        NSInteger total = toFetch.count;
        dispatch_async(dispatch_get_main_queue(), ^{
            overlay.itemLabel.text = LOC(@"SYNC_STARTING");
            overlay.progressView.progress = 0.0;
            overlay.countLabel.text = [NSString stringWithFormat:LOC(@"SYNC_COUNT_FMT"), (long)0, (long)total];
        });

        __block NSInteger fetched = 0, failed = 0;
        dispatch_group_t group = dispatch_group_create();
        // NSOperationQueue gives each in-flight fetch its own thread from its own
        // pool, so blocking that thread on a semaphore signaled by the
        // NSURLSession completion handler (which runs on URLSession's own
        // internal queue) can't deadlock -- unlike blocking inside the
        // completion handler's own queue, which could be serial.
        NSOperationQueue *queue = [[NSOperationQueue alloc] init];
        queue.maxConcurrentOperationCount = 4;
        syncQueue = queue;

        for (NSDictionary *entry in toFetch) {
            NSString *vid = entry[@"video_id"];
            NSString *display = entry[@"display"];
            dispatch_group_enter(group);
            [queue addOperationWithBlock:^{
                if (cancelled) { dispatch_group_leave(group); return; }
                dispatch_async(dispatch_get_main_queue(), ^{
                    overlay.itemLabel.text = display;
                });
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                NSString *songURLStr = [NSString stringWithFormat:@"%@/api/lyrics?v=%@&lang=%@%@", base, vid,
                                         [lang stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]],
                                         YTMULyricsPreference(@"lyricsAutoZhConvert", YES) ? @"&az=1" : @""];
                NSURL *songURL = [NSURL URLWithString:songURLStr];
                __block BOOL ok = NO;
                if (!songURL) {
                    dispatch_semaphore_signal(done);
                } else {
                    NSURLSessionDataTask *songTask = [[NSURLSession sharedSession] dataTaskWithURL:songURL
                        completionHandler:^(NSData *songData, NSURLResponse *songResp, NSError *songErr) {
                        if (songData && !songErr) {
                            NSDictionary *songRoot = [NSJSONSerialization JSONObjectWithData:songData options:0 error:nil];
                            NSArray *lyrics = [songRoot isKindOfClass:[NSDictionary class]] ? songRoot[@"lyrics"] : nil;
                            if ([lyrics isKindOfClass:[NSArray class]] && lyrics.count > 0) {
                                NSDictionary *toSave = @{@"lyrics": lyrics, @"ts": @([[NSDate date] timeIntervalSince1970]), @"videoID": vid, @"cv": @(YTMULyricsCacheFormatVersion())};
                                NSData *out = [NSJSONSerialization dataWithJSONObject:toSave options:0 error:nil];
                                NSString *path = [weakSelf ytmu_cachePathForVideoID:vid];
                                ok = out && path && [out writeToFile:path atomically:YES];
                            }
                        }
                        dispatch_semaphore_signal(done);
                    }];
                    [songTask resume];
                    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (ok) fetched++; else failed++;
                    overlay.progressView.progress = (float)(fetched + failed) / (float)total;
                    NSString *countBase = [NSString stringWithFormat:LOC(@"SYNC_COUNT_FMT"), (long)(fetched + failed), (long)total];
                    overlay.countLabel.text = failed > 0
                        ? [countBase stringByAppendingString:[NSString stringWithFormat:LOC(@"SYNC_FAILED_SUFFIX"), (long)failed]]
                        : countBase;
                });
                dispatch_group_leave(group);
            }];
        }

        dispatch_group_notify(group, dispatch_get_main_queue(), ^{
            if (cancelled) return; // overlay already dismissed by the cancel handler
            [overlay dismissAnimated];
            UIAlertController *doneAlert = [UIAlertController alertControllerWithTitle:LOC(@"SYNC_COMPLETE")
                message:[NSString stringWithFormat:LOC(@"SYNC_COMPLETE_MSG"), (long)fetched,
                         failed > 0 ? [NSString stringWithFormat:LOC(@"SYNC_FAIL_PAREN"), (long)failed] : @""]
                preferredStyle:UIAlertControllerStyleAlert];
            [doneAlert addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:doneAlert animated:YES completion:nil];
            [weakSelf loadPreview];
            [weakSelf.tableView reloadData];
        });
    }];
    [listTask resume];
}

// ============================================================
// Batch sync: hash local cache -> POST /api/lyrics/sync -> save need[]
// -> poll regen job if server is regenerating missing lyrics.
// ============================================================

- (void)startBatchSync {
    NSString *base   = [self ytmu_apiBase];
    NSString *lang   = [self ytmu_targetLang];
    BOOL autoZh      = YTMULyricsPreference(@"lyricsAutoZhConvert", YES);
    NSInteger cv     = YTMULyricsCacheFormatVersion();

    // Collect all cache entries (video_id + hash + cv) from LyricsCore.
    NSArray *cacheEntries = YTMULyricsCacheEntries();
    if (!cacheEntries.count) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"SYNC_NOTHING")
            message:LOC(@"SYNC_NOTHING_MSG") preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }

    YTMUSyncProgressOverlay *overlay = [[YTMUSyncProgressOverlay alloc] initWithFrame:self.view.bounds];
    overlay.titleLabel.text  = LOC(@"BATCH_TITLE");
    overlay.itemLabel.text   = [NSString stringWithFormat:LOC(@"BATCH_HASHING"), (unsigned long)cacheEntries.count];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.alpha = 0.0;
    [self.view addSubview:overlay];
    [UIView animateWithDuration:0.15 animations:^{ overlay.alpha = 1.0; }];

    __block BOOL cancelled = NO;
    __weak YTMUSyncProgressOverlay *weakOverlay = overlay;
    __weak typeof(self) weakSelf = self;
    overlay.onCancel = ^{
        cancelled = YES;
        [weakOverlay dismissAnimated];
    };

    // Build entries array for the POST body.
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:cacheEntries.count];
    for (NSDictionary *e in cacheEntries) {
        NSString *vid  = e[@"video_id"];
        NSString *hash = e[@"hash"];
        if (!vid.length || !hash.length) continue;
        NSInteger entryCV = [e[@"cv"] integerValue] ?: cv;
        [entries addObject:@{@"video_id": vid, @"hash": hash, @"cv": @(entryCV), @"tier": e[@"tier"] ?: @""}];
    }

    NSDictionary *body = @{
        @"lang":       lang,
        @"auto_zh":    @(autoZh),
        @"entries":    entries,
        @"regenerate": @YES,
        @"max_items":  @500,
    };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!bodyData) {
        [overlay dismissAnimated];
        return;
    }

    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/lyrics/sync", base]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = bodyData;

    dispatch_async(dispatch_get_main_queue(), ^{
        weakOverlay.itemLabel.text = LOC(@"BATCH_UPLOADING");
    });

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (cancelled) return;
        if (!data || error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakOverlay dismissAnimated];
                UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"SYNC_FAILED")
                    message:error.localizedDescription ?: LOC(@"SYNC_NO_RESPONSE")
                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:a animated:YES completion:nil];
            });
            return;
        }
        NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![root isKindOfClass:[NSDictionary class]]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakOverlay dismissAnimated];
                UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"SYNC_FAILED")
                    message:LOC(@"SYNC_BAD_RESPONSE") preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:a animated:YES completion:nil];
            });
            return;
        }

        NSArray *need      = root[@"need"]      ?: @[];
        NSArray *missing   = root[@"missing"]   ?: @[];
        NSString *jobID    = root[@"job_id"];
        NSInteger okCount  = [root[@"ok_count"] integerValue];

        // Save all need[] entries to local cache.
        NSInteger saved = 0;
        for (NSDictionary *entry in need) {
            NSString *vid    = entry[@"videoID"];
            NSArray  *lyrics = entry[@"lyrics"];
            if (!vid.length || ![lyrics isKindOfClass:[NSArray class]] || !lyrics.count) continue;
            NSString *path = [weakSelf ytmu_cachePathForVideoID:vid];
            if (!path) continue;
            NSDictionary *toSave = @{
                @"lyrics":  lyrics,
                @"ts":      @([[NSDate date] timeIntervalSince1970]),
                @"videoID": vid,
                @"cv":      entry[@"cv"] ?: @(cv),
            };
            NSData *out = [NSJSONSerialization dataWithJSONObject:toSave options:0 error:nil];
            if (out && [out writeToFile:path atomically:YES]) saved++;
        }

        if (!jobID || !jobID.length || missing.count == 0) {
            // No regen job needed — show summary and done.
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakOverlay dismissAnimated];
                NSString *msg = [NSString stringWithFormat:LOC(@"BATCH_SUMMARY_FMT"),
                                 (long)okCount, (long)saved, (long)missing.count];
                UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"BATCH_COMPLETE")
                    message:msg preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:a animated:YES completion:nil];
                [weakSelf loadPreview];
                [weakSelf.tableView reloadData];
            });
            return;
        }

        // Poll the regen job.
        dispatch_async(dispatch_get_main_queue(), ^{
            weakOverlay.itemLabel.text = [NSString stringWithFormat:LOC(@"BATCH_REGEN_FMT"), (unsigned long)missing.count];
            weakOverlay.progressView.progress = 0.0;
            weakOverlay.countLabel.text       = [NSString stringWithFormat:LOC(@"SYNC_COUNT_FMT"), (long)0, (long)missing.count];
        });

        NSString *statusURLStr = [NSString stringWithFormat:@"%@/api/lyrics/sync/status/%@", base, jobID];
        NSURL *statusURL = [NSURL URLWithString:statusURLStr];
        NSString *stopURLStr   = [NSString stringWithFormat:@"%@/api/lyrics/sync/stop/%@", base, jobID];
        NSURL *stopURL = [NSURL URLWithString:stopURLStr];

        // Register cancel: also stop the server-side job.
        weakOverlay.onCancel = ^{
            cancelled = YES;
            if (stopURL) {
                NSMutableURLRequest *stopReq = [NSMutableURLRequest requestWithURL:stopURL];
                stopReq.HTTPMethod = @"POST";
                NSURLSessionDataTask *stopTask = [[NSURLSession sharedSession] dataTaskWithRequest:stopReq
                    completionHandler:^(NSData *d, NSURLResponse *r, NSError *e){}];
                [stopTask resume];
            }
            [weakOverlay dismissAnimated];
        };

        __block NSInteger regenSaved = saved;
        // Recursive poll block (runs on a background queue).
        // Use weak/strong pair to avoid ARC retain cycle (-Warc-retain-cycles).
        dispatch_queue_t bgQ = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
        __block __weak void (^weakPoll)(void);
        void (^strongPoll)(void);
        weakPoll = strongPoll = ^{
            if (cancelled) return;
            void (^localPoll)(void) = weakPoll; // keep alive for the duration
            NSURLSessionDataTask *pollTask = [[NSURLSession sharedSession] dataTaskWithURL:statusURL
                completionHandler:^(NSData *sd, NSURLResponse *sr, NSError *se) {
                if (cancelled) return;
                NSDictionary *status = nil;
                if (sd) status = [NSJSONSerialization JSONObjectWithData:sd options:0 error:nil];
                NSString *state   = status[@"state"] ?: @"running";
                NSInteger done    = [status[@"done"] integerValue];
                NSInteger total2  = [status[@"total"] integerValue] ?: (NSInteger)missing.count;
                NSInteger succ    = [status[@"succeeded"] integerValue];

                // Fetch and save any newly completed items we haven't stored yet.
                NSArray *results  = status[@"results"] ?: @[];
                for (NSDictionary *r in results) {
                    if (![r[@"status"] isEqualToString:@"regenerated"]) continue;
                    NSString *vid2 = r[@"video_id"];
                    if (!vid2.length) continue;
                    NSString *path2 = [weakSelf ytmu_cachePathForVideoID:vid2];
                    if (!path2 || [[NSFileManager defaultManager] fileExistsAtPath:path2]) continue;
                    NSString *lURLStr = [NSString stringWithFormat:@"%@/api/lyrics?v=%@&lang=%@%@",
                                         base, vid2,
                                         [lang stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]],
                                         autoZh ? @"&az=1" : @""];
                    NSURL *lURL = [NSURL URLWithString:lURLStr];
                    if (!lURL) continue;
                    dispatch_semaphore_t sem2 = dispatch_semaphore_create(0);
                    NSURLSessionDataTask *lTask = [[NSURLSession sharedSession] dataTaskWithURL:lURL
                        completionHandler:^(NSData *ld, NSURLResponse *lr, NSError *le) {
                        if (ld && !le) {
                            NSDictionary *lRoot = [NSJSONSerialization JSONObjectWithData:ld options:0 error:nil];
                            NSArray *ly2 = [lRoot isKindOfClass:[NSDictionary class]] ? lRoot[@"lyrics"] : nil;
                            if ([ly2 isKindOfClass:[NSArray class]] && ly2.count) {
                                NSDictionary *ts2 = @{@"lyrics": ly2, @"ts": @([[NSDate date] timeIntervalSince1970]), @"videoID": vid2, @"cv": @(cv)};
                                NSData *out2 = [NSJSONSerialization dataWithJSONObject:ts2 options:0 error:nil];
                                if (out2 && [out2 writeToFile:path2 atomically:YES]) regenSaved++;
                            }
                        }
                        dispatch_semaphore_signal(sem2);
                    }];
                    [lTask resume];
                    dispatch_semaphore_wait(sem2, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
                }

                dispatch_async(dispatch_get_main_queue(), ^{
                    weakOverlay.progressView.progress = total2 > 0 ? (float)done / (float)total2 : 1.0;
                    weakOverlay.countLabel.text = [NSString stringWithFormat:LOC(@"BATCH_REGEN_COUNT_FMT"), (long)done, (long)total2, (long)regenSaved];
                });

                if ([state isEqualToString:@"complete"] || [state isEqualToString:@"stopped"]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [weakOverlay dismissAnimated];
                        NSString *msg = [NSString stringWithFormat:LOC(@"BATCH_SUMMARY2_FMT"),
                                         (long)okCount, (long)saved, (long)succ, (long)(missing.count - succ)];
                        UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"BATCH_COMPLETE")
                            message:msg preferredStyle:UIAlertControllerStyleAlert];
                        [a addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
                        [weakSelf presentViewController:a animated:YES completion:nil];
                        [weakSelf loadPreview];
                        [weakSelf.tableView reloadData];
                    });
                    return;
                }
                // Still running — wait 2s then poll again.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), bgQ, localPoll);
            }];
            [pollTask resume];
        };
        dispatch_async(bgQ, strongPoll);
    }];
    [task resume];
}

// ============================================================
// Playlist sync: prompt for URL/ID -> POST /api/playlist/sync
// -> poll status -> show found list, hide unlyriced.
// ============================================================

- (void)startPlaylistSync {
    NSString *base = [self ytmu_apiBase];
    NSString *lang = [self ytmu_targetLang];
    BOOL autoZh    = YTMULyricsPreference(@"lyricsAutoZhConvert", YES);

    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:LOC(@"PLAYLIST_PROMPT_TITLE")
        message:LOC(@"PLAYLIST_PROMPT_MSG")
        preferredStyle:UIAlertControllerStyleAlert];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"PLxxxxxxxx or https://music.youtube.com/playlist?list=PL…";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [prompt addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [prompt addAction:[UIAlertAction actionWithTitle:LOC(@"SYNC_BTN") style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *input = [prompt.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!input.length) return;
        [weakSelf _doPlaylistSync:input base:base lang:lang autoZh:autoZh];
    }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)_doPlaylistSync:(NSString *)playlistInput base:(NSString *)base lang:(NSString *)lang autoZh:(BOOL)autoZh {
    YTMUSyncProgressOverlay *overlay = [[YTMUSyncProgressOverlay alloc] initWithFrame:self.view.bounds];
    overlay.titleLabel.text  = LOC(@"PLAYLIST_TITLE");
    overlay.itemLabel.text   = LOC(@"PLAYLIST_CONTACTING");
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.alpha = 0.0;
    [self.view addSubview:overlay];
    [UIView animateWithDuration:0.15 animations:^{ overlay.alpha = 1.0; }];

    __block BOOL cancelled = NO;
    __weak YTMUSyncProgressOverlay *weakOverlay = overlay;
    __weak typeof(self) weakSelf = self;

    NSDictionary *body = @{
        @"playlist_id": playlistInput,
        @"lang":        lang,
        @"auto_zh":     @(autoZh),
    };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!bodyData) { [overlay dismissAnimated]; return; }

    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/playlist/sync", base]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = bodyData;
    req.timeoutInterval = 30;

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (cancelled) return;
        if (!data || error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakOverlay dismissAnimated];
                UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"PLAYLIST_FAILED")
                    message:error.localizedDescription ?: LOC(@"PLAYLIST_NO_RESPONSE") preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:a animated:YES completion:nil];
            });
            return;
        }
        NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *jobID = [root isKindOfClass:[NSDictionary class]] ? root[@"job_id"] : nil;
        if (!jobID.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakOverlay dismissAnimated];
                NSString *errMsg = root[@"error"] ?: LOC(@"PLAYLIST_NO_JOB");
                UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"PLAYLIST_FAILED")
                    message:errMsg preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf presentViewController:a animated:YES completion:nil];
            });
            return;
        }

        NSURL *statusURL = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/playlist/sync/status/%@", base, jobID]];
        NSURL *stopURL   = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/playlist/sync/stop/%@", base, jobID]];
        weakOverlay.onCancel = ^{
            cancelled = YES;
            if (stopURL) {
                NSMutableURLRequest *sr = [NSMutableURLRequest requestWithURL:stopURL];
                sr.HTTPMethod = @"POST";
                NSURLSessionDataTask *stopTask2 = [[NSURLSession sharedSession] dataTaskWithRequest:sr
                    completionHandler:^(NSData *d, NSURLResponse *r, NSError *e){}];
                [stopTask2 resume];
            }
            [weakOverlay dismissAnimated];
        };

        dispatch_async(dispatch_get_main_queue(), ^{
            weakOverlay.itemLabel.text = LOC(@"PLAYLIST_FETCHING");
        });

        dispatch_queue_t bgQ = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
        __block __weak void (^weakPoll2)(void);
        void (^strongPoll2)(void);
        weakPoll2 = strongPoll2 = ^{
            if (cancelled) return;
            void (^localPoll2)(void) = weakPoll2;
            NSURLSessionDataTask *pollTask2 = [[NSURLSession sharedSession] dataTaskWithURL:statusURL
                completionHandler:^(NSData *sd, NSURLResponse *sr2, NSError *se) {
                if (cancelled) return;
                NSDictionary *st = nil;
                if (sd) st = [NSJSONSerialization JSONObjectWithData:sd options:0 error:nil];
                NSString *state   = st[@"state"]  ?: @"running";
                NSInteger done    = [st[@"done"]   integerValue];
                NSInteger total   = [st[@"total"]  integerValue];
                NSInteger found   = [st[@"found"]  integerValue];
                NSString *current = st[@"current"] ?: @"";

                dispatch_async(dispatch_get_main_queue(), ^{
                    weakOverlay.itemLabel.text = current.length ? current : state;
                    if (total > 0) {
                        weakOverlay.progressView.progress = (float)done / (float)total;
                        weakOverlay.countLabel.text = [NSString stringWithFormat:LOC(@"PLAYLIST_TRACKS_FMT"), (long)done, (long)total, (long)found];
                    }
                });

                if ([state isEqualToString:@"complete"] || [state isEqualToString:@"stopped"]) {
                    NSArray *tracks       = st[@"tracks"]   ?: @[];
                    NSMutableArray *foundList     = [NSMutableArray array];
                    NSMutableArray *unlyricedList = [NSMutableArray array];
                    for (NSDictionary *t in tracks) {
                        NSString *tag   = t[@"tag"]   ?: @"";
                        NSString *title = t[@"title"] ?: t[@"video_id"] ?: @"";
                        if ([tag isEqualToString:@"found"])     [foundList addObject:title];
                        else if ([tag isEqualToString:@"unlyriced"]) [unlyricedList addObject:title];
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [weakOverlay dismissAnimated];
                        NSMutableString *msg = [NSMutableString string];
                        [msg appendFormat:LOC(@"PLAYLIST_SUMMARY_FMT"),
                             (long)foundList.count, (long)unlyricedList.count,
                             (long)([st[@"error_count"] integerValue])];
                        if (foundList.count > 0 && foundList.count <= 10) {
                            [msg appendString:LOC(@"PLAYLIST_FOUND_HDR")];
                            for (NSString *s in foundList) [msg appendFormat:@"  %@\n", s];
                        }
                        UIAlertController *a = [UIAlertController alertControllerWithTitle:LOC(@"PLAYLIST_COMPLETE")
                            message:msg preferredStyle:UIAlertControllerStyleAlert];
                        [a addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
                        [weakSelf presentViewController:a animated:YES completion:nil];
                        [weakSelf loadPreview];
                        [weakSelf.tableView reloadData];
                    });
                    return;
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), bgQ, localPoll2);
            }];
            [pollTask2 resume];
        };
        dispatch_async(bgQ, strongPoll2);
    }];
    [task resume];
}


- (void)textFieldDidEndEditing:(UITextField *)textField {
    NSString *key = textField.accessibilityIdentifier;
    if (!key.length) return;


    if ([key isEqualToString:@"lyricsApiEndpoint"]) {
        NSString *urlStr = [textField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // Strip a trailing slash so URL concatenation elsewhere never double-slashes.
        while ([urlStr hasSuffix:@"/"]) urlStr = [urlStr substringToIndex:urlStr.length - 1];
        NSURL *url = [NSURL URLWithString:urlStr];
        BOOL valid = url && url.scheme && url.host && ([url.scheme isEqualToString:@"https"] || [url.scheme isEqualToString:@"http"]);
        if (!valid) urlStr = @"https://ytmtranslate.chiuhuang.dev";
        NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
        d[key] = urlStr;
        [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
        textField.text = urlStr;
        return;
    }

    if ([key hasPrefix:@"lyricsOffset_"]) {
        NSString *vid = [key substringFromIndex:13];
        double offset = [textField.text doubleValue];
        if (offset > 30.0) offset = 30.0;
        if (offset < -30.0) offset = -30.0;
        YTMULyricsSetOffsetForVideoID(vid, offset);
        textField.text = [NSString stringWithFormat:@"%.1f", offset];
        return;
    }

    NSInteger v = [textField.text integerValue];
    if (v <= 0) v = ([key isEqualToString:@"lyricsCacheMaxCount"] ? 200 : 50);
    if ([key isEqualToString:@"lyricsCacheMaxCount"] && v > 2000) v = 2000;
    if ([key isEqualToString:@"lyricsCacheMaxSizeMB"] && v > 500) v = 500;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"]];
    d[key] = @(v);
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
    textField.text = [NSString stringWithFormat:@"%ld", (long)v];
}

- (UIView *)KBToolbar:(UITextField *)textField {
    UIToolbar *tb = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width, 44)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(hideKeyboard)];
    tb.items = @[flex, done];
    return tb;
}
- (void)hideKeyboard { [self.view endEditing:YES]; }

@end
