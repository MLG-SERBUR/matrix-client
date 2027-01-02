using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using Windows.Media.Core;

namespace Elephano;

public sealed partial class MainPage : Page
{
    public abstract class Vm : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler? PropertyChanged;
        protected void Raise([CallerMemberName] string? n = null) =>
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(n));
        protected void RaiseAll() => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(null));
    }

    public sealed class RoomVm : Vm
    {
        public required MatrixRoom Room { get; init; }
        public string Name => Room.Name;
        public string Initial => string.IsNullOrEmpty(Room.Name) ? "?"
            : System.Globalization.StringInfo.GetNextTextElement(Room.Name).ToUpperInvariant();
        public string? SectionHeader { get; init; }
        public Visibility HeaderVisibility => SectionHeader != null
            ? Visibility.Visible : Visibility.Collapsed;
        public Visibility RowVisibility => SectionHeader == null
            ? Visibility.Visible : Visibility.Collapsed;
        public string Preview => Room.IsSpaceRoom
            ? "Space" + (Room.Topic.Length > 0 ? " · " + Room.Topic : "")
            : Room.Timeline.LastOrDefault(e => e.Type != "m.reaction"
                && !e.Edited) is { } e
            ? e.SystemLabel ?? $"{NameOf(Room, e.Sender)}: {PreviewText(e)}"
            : Room.Topic;
        // Date stamp: today time, yesterday, weekday this week,
        // else date (year when not this year).
        public string Time => Room.IsSpaceRoom ? "›"
            : Room.LastTs == 0 ? "" : Stamp(Room.LastTs);
        public static string Stamp(long ts)
        {
            var t = DateTimeOffset.FromUnixTimeMilliseconds(ts).LocalDateTime;
            var today = DateTime.Today;
            if (t.Date == today) return t.ToString("HH:mm");
            if (t.Date == today.AddDays(-1)) return "Yesterday";
            if (t.Date > today.AddDays(-7)) return t.ToString("ddd");
            return t.Year == today.Year ? t.ToString("MMM d")
                : t.ToString("MMM d, yyyy");
        }
        public static string NameOf(MatrixRoom? room, string userId) =>
            room != null && room.MemberNames.TryGetValue(userId, out var n)
                && n.Length > 0 ? n : Short(userId);
        // One-line preview: never a bare filename / raw type.
        public static string PreviewText(MatrixEvent e) =>
            e.Redacted ? "🗑 Message deleted"
            : e.Type == "m.room.encrypted" ? "🔒 " + (e.DecryptError ?? "Encrypted message")
            : e.SystemLabel ?? (e.MsgType switch
            {
                "m.image" when IsFilename(e.Body) => "📷 Photo",
                "m.video" when IsFilename(e.Body) => "🎬 Video",
                "m.audio" when IsFilename(e.Body) => "🎵 Audio",
                "m.sticker" => "🏷 Sticker",
                "m.file" => "📎 " + (e.Filename ?? e.Body),
                _ => e.Body,
            });
        public string Unread => Room.NotificationCount > 0 ? Room.NotificationCount.ToString() : "";
        public Visibility UnreadVisibility => Room.NotificationCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        // Red badge when a highlight/mention waits (Eleflant parity),
        // purple for plain unread. Unread room names bold.
        public Brush BadgeBrush => new SolidColorBrush(Room.HighlightCount > 0
            ? Windows.UI.Color.FromArgb(255, 0xE5, 0x48, 0x4D)
            : Windows.UI.Color.FromArgb(255, 0x8E, 0x6C, 0xC8));
        public Windows.UI.Text.FontWeight NameWeight =>
            Room.NotificationCount > 0
                ? Microsoft.UI.Text.FontWeights.Bold
                : Microsoft.UI.Text.FontWeights.SemiBold;
        private BitmapImage? _avatar;
        public BitmapImage? Avatar { get => _avatar; set { _avatar = value; Raise(); } }
        public string AvatarLoadedMxc = "\0"; // mxc Avatar reflects
        public void Refresh() => RaiseAll();
        public static bool IsFilename(string b) =>
            b.Contains('.') && !b.Contains(' ') && b.Length < 120;
        public static string Short(string mxid) =>
            mxid.StartsWith('@') && mxid.Contains(':') ? mxid[1..mxid.IndexOf(':')] : mxid;
    }

    public sealed class Row : Vm
    {
        public required string EventId { get; init; }
        public required string Sender { get; init; }
        public string SenderId = "";
        private BitmapImage? _senderAvatar;
        public BitmapImage? SenderAvatar { get => _senderAvatar;
            set { _senderAvatar = value; Raise(); } }
        public string SenderAvatarMxc = "\0";
        public string Header { get; set; } = "";
        public string Body { get; set; } = "";
        public string Reply { get; set; } = "";
        public string? ReplyTargetId;
        public string Reactions { get; set; } = "";
        public ObservableCollection<ReactionVm> ReactionPills { get; } = new();
        public string DateLabel { get; set; } = "";
        public Visibility DateDividerVisibility => DateLabel.Length > 0
            ? Visibility.Visible : Visibility.Collapsed;
        public string SystemLabel { get; set; } = "";
        public bool IsSystem => SystemLabel.Length > 0;
        public Visibility SystemVisibility => IsSystem
            ? Visibility.Visible : Visibility.Collapsed;
        public Visibility ContentVisibility => IsSystem
            ? Visibility.Collapsed : Visibility.Visible;
        public bool Grouped { get; set; }
        public bool UnreadStart { get; set; }
        public bool IsFile { get; set; }
        public string? ThumbMxc;
        private bool _thumbFailed;
        public bool ThumbFailed { get => _thumbFailed;
            set { _thumbFailed = value; Raise(); Raise(nameof(ThumbFailedVisibility)); } }
        public Visibility UnreadDividerVisibility => UnreadStart
            ? Visibility.Visible : Visibility.Collapsed;
        public string FileMeta = "";
        private bool _fileBusy;
        public bool FileBusy { get => _fileBusy;
            set { _fileBusy = value; Raise(); Raise(nameof(FileLabel)); Raise(nameof(FileEnabled)); } }
        public bool FileEnabled => !_fileBusy && MediaMxc != null;
        public string FileLabel => (FileBusy ? "⏳ Downloading… "
            : IsAudio ? "🎵 " : "📎 ") + Body
            + (FileMeta.Length > 0 ? $"  ·  {FileMeta}" : "")
            + (FileBusy ? "" : "  ·  tap to download/open");
        public Visibility FileVisibility => IsFile && Body.Length > 0
            ? Visibility.Visible : Visibility.Collapsed;
        public Visibility ThumbFailedVisibility => ThumbFailed && Thumb == null
            ? Visibility.Visible : Visibility.Collapsed;
        private BitmapImage? _thumb;
        public BitmapImage? Thumb { get => _thumb; set { _thumb = value; Raise(); Raise(nameof(ThumbVisibility)); Raise(nameof(ThumbBoxVisibility)); } }
        public bool ThumbRequested;
        public string? MediaMxc; public string MediaName = "";
        // E2EE: encrypted-media file objects + request-keys action
        // for undecryptable rows.
        public string? FileJson; public string? ThumbFileJson;
        public string? EncryptedSessionId; public string? EncryptedSenderKey;
        public bool Undecryptable;
        public Visibility RequestKeysVisibility => Undecryptable
            ? Visibility.Visible : Visibility.Collapsed;
        private string? _videoPath;
        public string? VideoPath { get => _videoPath; set { _videoPath = value; Raise(); Raise(nameof(VideoVisibility)); Raise(nameof(PlayVisibility)); Raise(nameof(VideoSource)); } }
        public bool IsPlayable;
        public bool IsVideo => IsPlayable && MediaMxc != null;
        public MediaSource? VideoSource => VideoPath == null ? null
            : MediaSource.CreateFromUri(new Uri(VideoPath));
        public Visibility VideoVisibility => VideoPath != null ? Visibility.Visible : Visibility.Collapsed;
        public Visibility PlayVisibility => IsVideo && VideoPath == null ? Visibility.Visible : Visibility.Collapsed;
        public bool IsAudio;
        private bool _playing;
        public bool Playing { get => _playing;
            set { _playing = value; RaiseAll(); } }
        public bool PlayEnabled => !_playing;
        public string PlayLabel => _playing ? "⏳ Downloading…"
            : IsAudio ? "▶ Play audio" + MetaSuffix
            : "▶ Play video" + MetaSuffix;
        public string MetaSuffix = "";
        // Placeholder box at the media's aspect (fit 420x320, no
        // upscale past intrinsic) so layout does not jump when
        // the thumbnail lands; icon shows while it loads.
        // Properties, not fields: XAML {Binding} cannot bind to
        // fields, so Width/Height silently fell back to stretch
        // and every image filled the whole timeline width,
        // upscaling the 440px thumbnail ~2x (huge + blurry).
        private double _thumbW = 320, _thumbH = 180;
        public double ThumbW { get => _thumbW;
            set { _thumbW = value; Raise(); } }
        public double ThumbH { get => _thumbH;
            set { _thumbH = value; Raise(); } }
        private string _thumbPlaceholder = "🖼";
        public string ThumbPlaceholder { get => _thumbPlaceholder;
            set { _thumbPlaceholder = value; Raise(); } }
        public Visibility ThumbBoxVisibility => ThumbMxc != null
            && !IsSticker && !ThumbFailed
            ? Visibility.Visible : Visibility.Collapsed;
        private double _videoW = 420, _videoH = 236;
        public double VideoW { get => _videoW;
            set { _videoW = value; Raise(); } }
        public double VideoH { get => _videoH;
            set { _videoH = value; Raise(); } }
        public string Initial => Sender.Length > 0
            ? System.Globalization.StringInfo.GetNextTextElement(Sender).ToUpperInvariant() : "?";
        public Visibility ReplyVisibility => Reply.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        public Visibility ReactionsVisibility => Reactions.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        public Visibility BodyVisibility => Body.Length > 0 && !IsFile
            && !SpoilerHidden && PollQuestion.Length == 0
            ? Visibility.Visible : Visibility.Collapsed;
        public Visibility ThumbVisibility => Thumb != null && !IsSticker
            ? Visibility.Visible : Visibility.Collapsed;
        // Hidden spoiler media: tiny decode upscaled (blurry)
        // plus dimmed, under the reveal button.
        public double ThumbOpacity => SpoilerHidden ? 0.35 : 1.0;
        public Visibility StickerVisibility => Thumb != null && IsSticker
            && !SpoilerHidden
            ? Visibility.Visible : Visibility.Collapsed;
        public Visibility HeaderVisibility => Grouped || IsSystem ? Visibility.Collapsed : Visibility.Visible;
        public Visibility AvatarVisibility => Grouped || IsSystem ? Visibility.Collapsed : Visibility.Visible;
        private bool _highlight;
        public bool Highlight { get => _highlight; set { _highlight = value; Raise(); Raise(nameof(HighlightVisibility)); } }
        public Visibility HighlightVisibility => Highlight ? Visibility.Visible : Visibility.Collapsed;
        public bool Pinned { get; set; }
        public Visibility PinnedVisibility => Pinned ? Visibility.Visible : Visibility.Collapsed;
        // Threads: "🧵 N replies" button on the root row.
        public string ThreadLabel { get; set; } = "";
        public Visibility ThreadVisibility => ThreadLabel.Length > 0
            ? Visibility.Visible : Visibility.Collapsed;
        // Read receipts: "👁 Seen by …" under the message.
        public string SeenBy { get; set; } = "";
        public Visibility SeenVisibility => SeenBy.Length > 0
            ? Visibility.Visible : Visibility.Collapsed;
        // Poll card (read-only; vote buttons disabled).
        public string PollQuestion { get; set; } = "";
        public string PollFooter { get; set; } = "";
        public ObservableCollection<PollAnswerVm> PollAnswers { get; } = new();
        public Visibility PollVisibility => PollQuestion.Length > 0
            ? Visibility.Visible : Visibility.Collapsed;
        // Custom emoji strip (MSC2545 emoticons / room pack).
        public ObservableCollection<EmojiVm> EmojiItems { get; } = new();
        public string EmojiSignature = "";
        public Visibility EmojiVisibility => EmojiItems.Count > 0
            ? Visibility.Visible : Visibility.Collapsed;
        public bool IsSticker { get; set; }
        // Spoiler: media/text hidden until reveal (per row,
        // session-only). Thumb loads tiny+pixelated while hidden.
        public bool IsSpoiler { get; set; }
        public string SpoilerReason { get; set; } = "";
        private bool _spoilerRevealed;
        public bool SpoilerRevealed { get => _spoilerRevealed;
            set { _spoilerRevealed = value; RaiseAll(); } }
        public bool SpoilerHidden => IsSpoiler && !SpoilerRevealed;
        public string SpoilerLabel => SpoilerReason.Length > 0
            ? $"🫣 Spoiler: {SpoilerReason} — tap to reveal"
            : "🫣 Spoiler — tap to reveal";
        public Visibility SpoilerVisibility => SpoilerHidden
            ? Visibility.Visible : Visibility.Collapsed;
        // Link preview card (preview_url).
        public string LinkUrl { get; set; } = "";
        public string LinkTitle { get; set; } = "";
        public string LinkDescription { get; set; } = "";
        private BitmapImage? _linkThumb;
        public BitmapImage? LinkThumb { get => _linkThumb;
            set { _linkThumb = value; Raise(); Raise(nameof(LinkThumbVisibility)); } }
        public bool LinkRequested;
        public Visibility LinkVisibility => LinkTitle.Length > 0
            || LinkDescription.Length > 0
            ? Visibility.Visible : Visibility.Collapsed;
        public Visibility LinkThumbVisibility => LinkThumb != null
            ? Visibility.Visible : Visibility.Collapsed;
        public void Refresh() => RaiseAll();
    }

    public sealed class ReactionVm : Vm
    {
        public required string Label { get; init; }
        public required bool Own { get; init; }
        public string Tip = "";
        // Own reaction highlighted (accent fill + border).
        public Brush PillBrush => new SolidColorBrush(Own
            ? Windows.UI.Color.FromArgb(255, 0x3D, 0x2C, 0x55)
            : Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30));
        public Brush PillBorder => new SolidColorBrush(Own
            ? Windows.UI.Color.FromArgb(255, 0xC9, 0xA7, 0xEB)
            : Windows.UI.Color.FromArgb(255, 0x4A, 0x3A, 0x5E));
    }

    public sealed class PollAnswerVm : Vm
    {
        public required string Text { get; init; }
        public string Bar { get; set; } = "";
        public string Count { get; set; } = "";
        public void Refresh() => RaiseAll();
    }

    public sealed class EmojiVm : Vm
    {
        public required string Mxc { get; init; }
        public required string Label { get; init; }
        private BitmapImage? _image;
        public BitmapImage? Image { get => _image;
            set { _image = value; Raise(); } }
    }

    private readonly MatrixClient _client = new();
    private readonly ObservableCollection<Row> _messages = new();
    private readonly Dictionary<string, Row> _rowByEvent = new();
    private readonly ObservableCollection<RoomVm> _rooms = new();
    private readonly Dictionary<string, RoomVm> _roomVmById = new();
    private string _spacesSignature = "";
    private string? _selectedSpaceId; // null = Home (all rooms)
    // Spaces drilled through to reach _selectedSpaceId (null
    // entry = Home), for the header back arrow. Rail/Home picks
    // reset it; back falls back to the hierarchy parent when
    // it is empty (Eleflant parity).
    private List<string?> _spaceStack = new();
    // Decoded space avatars by mxc: rail rebuilds (selection/unread)
    // must not flash initials while the cache file re-decodes.
    private readonly Dictionary<string, BitmapImage> _spaceAvatars = new();
    private MatrixRoom? _current;
    private CancellationTokenSource? _syncCts;
    private bool _suppressSelection;
    private bool _pinnedBottom = true;
    private ScrollViewer? _scroller;
    private DateTime _forceBottomUntil = DateTime.MinValue;
    private bool _loadingOlder;
    private int _searchSeq;
    private int _roomSearchSeq;
    private CancellationTokenSource? _roomSearchCts;
    // Inbox state survives panel close/reopen and failed loads:
    // items already shown are never dropped by an error. All and
    // Highlights cache separately (own items + next_token).
    private sealed class InboxState
    {
        public readonly List<MatrixClient.Notification> Items = new();
        public string? NextToken;
        public bool Loaded;
    }
    private readonly Dictionary<bool, InboxState> _inboxStates = new();
    private bool _inboxOnlyHighlight; // false = All (unified)
    private bool _inboxCurrentRoomOnly;
    private string? _inboxError;
    private bool _inboxLoading;
    private int _inboxSeq;
    private InboxState Inbox => _inboxStates.TryGetValue(
        _inboxOnlyHighlight, out var st)
        ? st : _inboxStates[_inboxOnlyHighlight] = new InboxState();
    // Which panel is open ("inbox"/"pins"/"search"/…), so a sync
    // that changes the current room's pins re-renders the pins
    // panel instead of leaving stale rows up.
    private string _panelKind = "";
    // Pinned messages panel state. Items are (event id, fetched
    // event or null when the server could not return it), newest
    // pin first. Fetched events cache by room+event; a pin whose
    // fetch failed is not cached, so Refresh retries it.
    private string? _pinsRoomId;
    private string _pinsSignature = "";
    private List<(string Id, MatrixEvent? Event)> _pinItems = new();
    private bool _pinsLoading;
    private string? _pinsError;
    private int _pinsSeq;
    private readonly Dictionary<string, MatrixEvent> _pinEventCache = new();
    // Jump history: where Back returns to (room, scroll offset,
    // pinned-to-bottom, space filter) captured before each
    // successful jump (pins/inbox/search).
    // FromBottom, not raw offset: a jump merges context events
    // above the old viewport, so the same offset lands on earlier
    // messages; distance from the bottom keeps the same content.
    private sealed record NavEntry(string RoomId, double FromBottom,
        bool PinnedBottom, string? SpaceId);
    private readonly List<NavEntry> _backStack = new();
    private DateTime _restoringUntil = DateTime.MinValue;
    private bool _narrow;
    private bool _showRooms = true;
    private string _syncError = "";
    private DateTime _statusAt = DateTime.MinValue;
    private bool _statusTransient;
    private DateTime _inboxRefreshedAt = DateTime.MinValue;

    private double _timelineMediaWidth;
    // Listen-only call state. The WebView instance survives
    // panel close/reopen while joined (re-adding a native
    // WebView can reload the page and drop the SFU connection),
    // so the call panel is never re-rendered wholesale while a
    // session is live — only its status line updates.
    private CallSession? _callSession;
    private Microsoft.UI.Xaml.Controls.WebView2? _callWebView;
    private TaskCompletionSource<bool>? _callPageReady;
    private List<RtcTransport> _callTransports = new();
    private List<string> _callNotes = new();
    private string _callStatus = "";
    private bool _callBusy;
    private TextBlock? _callStatusText;
    private static string? _livekitJs;
    public MainPage()
    {
        InitializeComponent();
        // Media boxes cap to timeline width; re-render when that
        // cap moves materially (panel open, window resize) so
        // media neither clips nor stays shrunk.
        Timeline.SizeChanged += (_, e) =>
        {
            double cap = Math.Max(160,
                Math.Min(420, e.NewSize.Width - 96));
            if (Math.Abs(cap - _timelineMediaWidth) < 40) return;
            _timelineMediaWidth = cap;
            if (_current != null) DispatcherQueue.TryEnqueue(
                Microsoft.UI.Dispatching.DispatcherQueuePriority.Low,
                () => { if (_current != null) UpdateTimeline(); });
        };
        Timeline.ItemsSource = _messages;
        Rooms.ItemsSource = _rooms;
        if (_client.Restore()) { LoginOverlay.Visibility = Visibility.Collapsed; StartSync(); }
    }

    private void LoginProgress(string s)
    {
        // Progress is neutral: a previous failure's red must not
        // carry into the retry.
        LoginStatus.Foreground = new SolidColorBrush(
            Windows.UI.Color.FromArgb(255, 0xF1, 0xEA, 0xF9));
        LoginStatus.Text = s;
    }

    private async void Login_Click(object sender, RoutedEventArgs e) =>
        await LoginAsync(() => _client.LoginSsoAsync(HomeserverBox.Text,
            LoginProgress, CancellationToken.None));

    private async void PasswordLogin_Click(object sender, RoutedEventArgs e) =>
        await LoginAsync(() => _client.LoginPasswordAsync(HomeserverBox.Text,
            UsernameBox.Text, PasswordBox.Password,
            LoginProgress, CancellationToken.None));

    private async Task LoginAsync(Func<Task> login)
    {
        // Busy: spinner + every field/button disabled, so a
        // double Enter/click cannot start a second login.
        LoginButton.IsEnabled = false;
        PasswordLoginButton.IsEnabled = false;
        HomeserverBox.IsEnabled = false;
        UsernameBox.IsEnabled = false;
        PasswordBox.IsEnabled = false;
        LoginBusy.Visibility = Visibility.Visible;
        LoginBusy.IsActive = true;
        LoginProgress("Signing in…");
        try
        {
            await login();
            PasswordBox.Password = "";
            LoginStatus.Text = "";
            LoginOverlay.Visibility = Visibility.Collapsed;
            StartSync();
        }
        catch (Exception ex)
        {
            LoginStatus.Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0xFF, 0x8A, 0x80));
            LoginStatus.Text = "Login failed: " + HumanError(ex);
        }
        finally
        {
            LoginButton.IsEnabled = true;
            PasswordLoginButton.IsEnabled = true;
            HomeserverBox.IsEnabled = true;
            UsernameBox.IsEnabled = true;
            PasswordBox.IsEnabled = true;
            LoginBusy.IsActive = false;
            LoginBusy.Visibility = Visibility.Collapsed;
        }
    }

    // Enter in any login field: advance to the next empty field,
    // else submit. Homeserver Enter included.
    private void LoginField_KeyDown(object sender,
        Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Enter
            || !PasswordLoginButton.IsEnabled) return;
        if (ReferenceEquals(sender, HomeserverBox)
            && UsernameBox.Text.Trim().Length == 0)
            UsernameBox.Focus(FocusState.Programmatic);
        else if (ReferenceEquals(sender, UsernameBox)
            && PasswordBox.Password.Length == 0)
            PasswordBox.Focus(FocusState.Programmatic);
        else PasswordLogin_Click(sender, e);
    }

    // Human error text, full detail kept: truncating at 160
    // chars hid the actual sync failure the user had to report.
    // The banner wraps + is selectable; the status line ellipsizes.
    private static string HumanError(Exception ex)
    {
        var m = ex.Message;
        string? friendly =
            ex is HttpRequestException or TaskCanceledException
            || m.Contains("timed out", StringComparison.OrdinalIgnoreCase)
            ? "couldn't reach the homeserver — check your connection"
            : m.Contains("401") || m.Contains("M_UNKNOWN_TOKEN")
            ? "session expired — sign in again"
            : m.Contains("429") || m.Contains("M_LIMIT_EXCEEDED")
            ? "rate limited by the homeserver — retrying shortly"
            : m.Contains("403") || m.Contains("M_FORBIDDEN")
            ? "the homeserver refused that request"
            : System.Text.RegularExpressions.Regex.IsMatch(m,
                    @"\b5\d\d\b")
            ? "homeserver error — retrying shortly"
            : null;
        return friendly == null || m.Contains(friendly) ? m
            : friendly + " — " + m;
    }

    // Transient status (jumped/space/failed/…) returns to the
    // synced line after a few seconds instead of sticking.
    private void SetStatus(string text, bool transient = true)
    {
        Status.Text = text;
        _statusAt = DateTime.UtcNow;
        _statusTransient = transient;
        Status.Foreground = new SolidColorBrush(
            text.Contains("failed") || text.StartsWith("⚠")
                ? Windows.UI.Color.FromArgb(255, 0xFF, 0x8A, 0x80)
                : Windows.UI.Color.FromArgb(255, 0x8E, 0x7C, 0xA8));
    }

    private string SyncedLine() =>
        $"signed in {_client.Session.UserId} · synced {DateTime.Now:HH:mm}";

    private bool _cryptoWired;
    private void StartSync()
    {
        SetStatus($"signed in {_client.Session.UserId} · syncing…",
            transient: false);
        // Crypto identity loads synchronously before the first
        // sync so to-device events queue durably; key upload +
        // queue processing + missing-key requests run async and
        // never block unencrypted rooms.
        _client.Crypto.Init();
        if (!_cryptoWired)
        {
            _cryptoWired = true;
            _client.Crypto.Changed += () => DispatcherQueue.TryEnqueue(() =>
            {
                Refresh(_client.Rooms.Keys.ToList());
                // Update the settings status line in place;
                // re-rendering would clobber a typed recovery key.
                if (_e2eeStatusText != null)
                    _e2eeStatusText.Text = E2eeStatusLine();
            });
            _client.Crypto.VerificationChanged += state =>
                DispatcherQueue.TryEnqueue(() =>
                    RenderVerification(state));
        }
        _ = _client.Crypto.StartAsync();
        _syncCts?.Cancel(); _syncCts = new CancellationTokenSource();
        _ = SyncLoop(_syncCts.Token);
    }

    private void SyncRetry_Click(object sender, RoutedEventArgs e) =>
        StartSync(); // immediate retry instead of the 5s backoff

    private async Task SyncLoop(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                var changed = await _client.SyncOnceAsync(ct);
                DispatcherQueue.TryEnqueue(() =>
                {
                    Refresh(changed);
                    if (_syncError.Length > 0)
                    {
                        _syncError = "";
                        SyncErrorBar.Visibility = Visibility.Collapsed;
                        SetStatus(SyncedLine(), transient: false);
                    }
                    else if (!_statusTransient
                        || DateTime.UtcNow - _statusAt
                            > TimeSpan.FromSeconds(5))
                        SetStatus(SyncedLine(), transient: false);
                });
            }
            catch (OperationCanceledException) { return; }
            catch (Exception ex)
            {
                DispatcherQueue.TryEnqueue(() =>
                {
                    _syncError = HumanError(ex);
                    SyncErrorText.Text = "⚠ Sync error: " + _syncError
                        + " (retrying automatically)";
                    SyncErrorBar.Visibility = Visibility.Visible;
                    SetStatus("⚠ sync error: " + _syncError,
                        transient: false);
                    if (_rooms.Count == 0)
                    {
                        RoomsEmpty.Text =
                            "No rooms yet — sync failed, retrying…";
                        RoomsEmpty.Visibility = Visibility.Visible;
                    }
                });
                await Task.Delay(5000, ct);
            }
        }
    }

    // Incremental: persistent collections, in-place VM updates, moves
    // only when order actually changes. No ItemsSource replacement,
    // no selection reset, no timeline clear on sync.
    private void Refresh(List<string> changed)
    {
        // Heartbeat sync with no room changes: touch nothing. Any
        // property set / collection move here flickers the whole view.
        if (changed.Count == 0 && _rooms.Count > 0 && _current != null) return;
        RebuildSpacesIfChanged();
        MatrixRoom? space = _selectedSpaceId != null
            && _client.Rooms.TryGetValue(_selectedSpaceId, out var sp) ? sp : null;
        var title = space?.Name ?? "Home";
        if (HomeTitle.Text != title)
        {
            HomeTitle.Text = title;
            ToolTipService.SetToolTip(HomeTitle, title);
        }
        UpdateSpaceHeader(space);
        // Eleflant parity: Home = all joined rooms; a space shows a
        // Subspaces section (direct child spaces, space order) then
        // Rooms = every non-space descendant, recency order. Inside
        // a space, hierarchy children show whether joined or not
        // (unjoined / outside the sliding-sync window still drill);
        // only Home and the rail are joined-only. Search matches
        // room names and loaded message bodies, scoped to the space.
        var query = RoomSearch.Text.Trim();
        bool Matches(MatrixRoom r) => query.Length == 0
            || r.Name.Contains(query, StringComparison.OrdinalIgnoreCase)
            || r.Timeline.Any(e => e.Body.Contains(query,
                StringComparison.OrdinalIgnoreCase));
        var ordered = new List<MatrixRoom>();
        var headers = new Dictionary<int, string>();
        if (space == null)
        {
            ordered = _client.Rooms.Values
                .Where(r => r.Joined && !r.IsSpaceRoom && Matches(r))
                .OrderByDescending(r => r.LastTs).ToList();
        }
        else
        {
            var descendants = DescendantIds(space);
            var subspaces = ChildSpacesOf(space).Where(Matches).ToList();
            var rooms = _client.Rooms.Values
                .Where(r => !r.IsSpaceRoom
                    && descendants.Contains(r.Id) && Matches(r))
                .OrderByDescending(r => r.LastTs).ToList();
            if (subspaces.Count > 0)
            {
                headers[0] = "Subspaces";
                ordered.AddRange(subspaces);
                if (rooms.Count > 0) headers[ordered.Count] = "Rooms";
            }
            ordered.AddRange(rooms);
        }
        // Materialize VMs with section-header rows interleaved.
        var wantedVms = new List<RoomVm>();
        for (int i = 0; i < ordered.Count; i++)
        {
            if (headers.TryGetValue(i, out var header))
                wantedVms.Add(HeaderVm(header));
            var room = ordered[i];
            if (!_roomVmById.TryGetValue(room.Id, out var vm))
                _roomVmById[room.Id] = vm = new RoomVm { Room = room };
            wantedVms.Add(vm);
            if (changed.Contains(room.Id)) vm.Refresh();
            if (vm.AvatarLoadedMxc != room.AvatarMxc)
            {
                vm.AvatarLoadedMxc = room.AvatarMxc;
                vm.Avatar = null;
                if (room.AvatarMxc.Length > 0) _ = LoadAvatarAsync(vm);
            }
        }
        if (headers.TryGetValue(ordered.Count, out var tail))
            wantedVms.Add(HeaderVm(tail));
        var wanted = new HashSet<RoomVm>(wantedVms);
        for (int i = _rooms.Count - 1; i >= 0; i--)
            if (!wanted.Contains(_rooms[i])) _rooms.RemoveAt(i);
        for (int i = 0; i < wantedVms.Count; i++)
        {
            int at = _rooms.IndexOf(wantedVms[i]);
            if (at < 0) _rooms.Insert(Math.Min(i, _rooms.Count), wantedVms[i]);
            else if (at != i) _rooms.Move(at, i);
        }
        if (_current == null && _rooms.FirstOrDefault(
                v => v.SectionHeader == null && !v.Room.IsSpaceRoom) is { } first)
        {
            _suppressSelection = true;
            Rooms.SelectedItem = first;
            _suppressSelection = false;
            SelectRoom(first.Room, scrollBottom: true);
        }
        else if (_current != null)
        {
            var vm = _rooms.FirstOrDefault(v => v.Room.Id == _current.Id);
            if (!ReferenceEquals(Rooms.SelectedItem, vm))
            {
                _suppressSelection = true;
                Rooms.SelectedItem = vm; // null when filtered out
                _suppressSelection = false;
            }
            if (changed.Contains(_current.Id)) UpdateTimeline();
            UpdateHeader();
        }
        RoomsEmpty.Visibility = ordered.Count == 0
            ? Visibility.Visible : Visibility.Collapsed;
        RoomsEmpty.Text = query.Length > 0 ? "No rooms match your search."
            : _client.Rooms.Count == 0 ? "No rooms yet — syncing…"
            : space != null ? $"No rooms in {space.Name}" : "No rooms";
        UpdateJumpButtons();
        // Pins panel follows the open room and live pin/unpin
        // state changes (m.room.pinned_events in required_state
        // or timeline state events).
        if (_panelKind == "pins" && _current != null && !_pinsLoading
            && _pinsSignature != PinsSignature(_current))
            _ = LoadPinsAsync();
        // Gallery follows new media in the open room.
        if (_panelKind == "gallery" && _current != null
            && changed.Contains(_current.Id))
            RenderGallery();
        // Inbox auto-refresh on sync changes (throttled; scroll
        // position is preserved by RenderInbox).
        if (_panelKind == "inbox" && changed.Count > 0
            && !_inboxLoading
            && DateTime.UtcNow - _inboxRefreshedAt
                > TimeSpan.FromSeconds(10))
        {
            _inboxRefreshedAt = DateTime.UtcNow;
            _ = LoadInboxAsync(refresh: true);
        }
    }

    private readonly Dictionary<string, RoomVm> _headerVms = new();
    private RoomVm HeaderVm(string text) =>
        _headerVms.TryGetValue(text, out var vm) ? vm
        : _headerVms[text] = new RoomVm
            { Room = new MatrixRoom { Id = "header:" + text },
              SectionHeader = text };

    // Direct child spaces, `order` hint then name (Eleflant parity).
    // Joined not required: hierarchy adds child spaces the user has
    // not joined (or that sit outside the sync window, Joined=false)
    // and they must still show under Subspaces and drill. The rail
    // tree passes joinedOnly so suggested spaces stay out of it.
    private List<MatrixRoom> ChildSpacesOf(MatrixRoom space,
        bool joinedOnly = false) => space.Children
        .Where(kv => _client.Rooms.TryGetValue(kv.Key, out var r)
            && (!joinedOnly || r.Joined) && r.IsSpaceRoom)
        .OrderBy(kv => kv.Value.Length > 0 ? kv.Value : "~",
            StringComparer.Ordinal)
        .ThenBy(kv => _client.Rooms[kv.Key].Name,
            StringComparer.OrdinalIgnoreCase)
        .Select(kv => _client.Rooms[kv.Key]).ToList();

    // Parent space from known m.space.child state, for the back
    // arrow when the subspace was picked from the rail rather
    // than drilled into. Joined parents win; name breaks ties.
    private MatrixRoom? ParentSpaceOf(string spaceId) => _client.Rooms.Values
        .Where(r => r.Id != spaceId && r.IsSpaceRoom
            && r.Children.ContainsKey(spaceId))
        .OrderByDescending(r => r.Joined)
        .ThenBy(r => r.Name, StringComparer.OrdinalIgnoreCase)
        .FirstOrDefault();

    private string _spaceHeaderMxc = "\0";
    private void UpdateSpaceHeader(MatrixRoom? space)
    {
        var vis = space != null ? Visibility.Visible : Visibility.Collapsed;
        if (SpaceHeaderAvatar.Visibility != vis)
            SpaceHeaderAvatar.Visibility = vis;
        // Back arrow + Home ride the space header (Eleflant
        // parity); Home itself needs neither.
        if (SpaceBackButton.Visibility != vis)
            SpaceBackButton.Visibility = vis;
        if (SpaceHomeButton.Visibility != vis)
            SpaceHomeButton.Visibility = vis;
        if (space != null)
        {
            var backName = _spaceStack.Count > 0
                ? _spaceStack[^1] is { } parentId
                    && _client.Rooms.TryGetValue(parentId, out var parent)
                    ? parent.Name : "Home"
                : ParentSpaceOf(space.Id)?.Name ?? "Home";
            ToolTipService.SetToolTip(SpaceBackButton,
                $"Back to {backName}");
        }
        SpaceHeaderInitial.Text = space == null ? "" : InitialOf(space.Name);
        var topic = space?.Topic ?? "";
        if (SpaceTopic.Text != topic) SpaceTopic.Text = topic;
        var tvis = topic.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (SpaceTopic.Visibility != tvis) SpaceTopic.Visibility = tvis;
        var mxc = space?.AvatarMxc ?? "";
        if (_spaceHeaderMxc != mxc)
        {
            _spaceHeaderMxc = mxc;
            SpaceHeaderBrush.ImageSource = null;
            if (mxc.Length > 0) _ = LoadAvatarBrushAsync(mxc, SpaceHeaderBrush);
        }
    }

    private string _headerAvatarMxc = "";
    private void UpdateHeader()
    {
        if (_current == null) return;
        if (RoomTitle.Text != _current.Name)
        {
            RoomTitle.Text = _current.Name;
            ToolTipService.SetToolTip(RoomTitle, _current.Name);
        }
        HeaderInitial.Text = InitialOf(_current.Name);
        if (_headerAvatarMxc != _current.AvatarMxc)
        {
            _headerAvatarMxc = _current.AvatarMxc;
            HeaderAvatarBrush.ImageSource = null;
            if (_current.AvatarMxc.Length > 0)
                _ = LoadAvatarBrushAsync(_current.AvatarMxc, HeaderAvatarBrush);
        }
        // Encrypted label like Eleflant; else topic, alias fallback.
        var topic = _current.Encrypted ? "🔒 Encrypted"
            : _current.Topic.Length > 0 ? _current.Topic : _current.Alias;
        if (RoomTopic.Text != topic) RoomTopic.Text = topic;
        var vis = topic.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (RoomTopic.Visibility != vis) RoomTopic.Visibility = vis;
        // Presence line: who among recent senders is online /
        // away, with status messages. Empty when the server has
        // presence disabled or nobody recent is known.
        var recentSenders = _current.Timeline.TakeLast(60)
            .Select(e => e.Sender).Distinct()
            .Where(u => u != _client.Session.UserId).ToList();
        var present = recentSenders
            .Where(u => _client.Presence.TryGetValue(u, out var p)
                && p.State is "online" or "unavailable")
            .Select(u =>
            {
                var p = _client.Presence[u];
                return PresenceDot(u).Trim() + " " + RoomVm.NameOf(_current, u)
                    + (p.StatusMsg.Length > 0 ? $" ({p.StatusMsg})" : "");
            }).ToList();
        var presenceText = present.Count > 0
            ? string.Join(" · ", present.Take(6))
              + (present.Count > 6 ? $" +{present.Count - 6} more" : "")
            : "";
        if (PresenceText.Text != presenceText)
            PresenceText.Text = presenceText;
        var pvis = presenceText.Length > 0
            ? Visibility.Visible : Visibility.Collapsed;
        if (PresenceText.Visibility != pvis)
            PresenceText.Visibility = pvis;
        int pins = _current.PinnedEventIds.Count;
        var pinsLabel = pins > 0 ? $"📌 {pins}" : "📌";
        if (!Equals(PinsButton.Content, pinsLabel))
        {
            PinsButton.Content = pinsLabel;
            ToolTipService.SetToolTip(PinsButton, pins > 0
                ? $"Pinned messages ({pins})" : "Pinned messages");
        }
    }

    private async Task<BitmapImage?> LoadBitmapAsync(string mxc, int width,
        bool crop = false, string? fileJson = null, int height = 0)
    {
        var file = await _client.ThumbnailAsync(mxc, width, crop,
            fileJson, height);
        if (file == null) return null;
        // Both axes for crop: width-only decode of a non-square
        // source kept its aspect and the avatar stretched it.
        var bmp = crop
            ? new BitmapImage { DecodePixelWidth = width, DecodePixelHeight = width }
            : new BitmapImage { DecodePixelWidth = width };
        // Stream source, not Uri(path): extensionless/odd paths failed
        // to decode, leaving images blank.
        using var fs = File.OpenRead(file);
        await bmp.SetSourceAsync(fs.AsRandomAccessStream());
        // Avatar guarantee: square or nothing. A non-square crop
        // result would stretch in the circular brush; initial
        // fallback beats a distorted picture.
        if (crop && bmp.PixelWidth != bmp.PixelHeight) return null;
        return bmp;
    }

    private async Task LoadAvatarAsync(RoomVm vm)
    {
        try
        {
            var mxc = vm.Room.AvatarMxc;
            var bmp = await LoadBitmapAsync(mxc, 96, crop: true);
            if (bmp != null) DispatcherQueue.TryEnqueue(() =>
            { _spaceAvatars[mxc] = bmp; if (vm.AvatarLoadedMxc == mxc) vm.Avatar = bmp; });
        }
        catch { vm.AvatarLoadedMxc = "\0"; }
    }

    private static string InitialOf(string name) =>
        string.IsNullOrEmpty(name) ? "?"
        : System.Globalization.StringInfo.GetNextTextElement(name).ToUpperInvariant();

    // All ids under a space, walking m.space.child through nested
    // subspaces. Cycle-safe; a room in two subspaces counts once.
    private HashSet<string> DescendantIds(MatrixRoom space)
    {
        var seen = new HashSet<string>();
        var stack = new Stack<string>(space.Children.Keys);
        while (stack.Count > 0)
        {
            var id = stack.Pop();
            if (!seen.Add(id)) continue;
            if (_client.Rooms.TryGetValue(id, out var child))
                foreach (var grand in child.Children.Keys) stack.Push(grand);
        }
        seen.Remove(space.Id);
        return seen;
    }

    private int SpaceUnread(MatrixRoom space) => DescendantIds(space)
        .Sum(id => _client.Rooms.TryGetValue(id, out var r) && !r.IsSpaceRoom
            ? r.NotificationCount : 0);

    private bool SpaceHighlight(MatrixRoom space) => DescendantIds(space)
        .Any(id => _client.Rooms.TryGetValue(id, out var r)
            && !r.IsSpaceRoom && r.HighlightCount > 0);

    // Rail tree (Eleflant parity): alphabetical roots, nested
    // subspaces indented under their parent, each space once,
    // cycle leftovers appended as roots.
    private List<(MatrixRoom Space, int Depth)> SpaceTree()
    {
        var all = _client.Rooms.Values
            .Where(r => r.Joined && r.IsSpaceRoom)
            .OrderBy(r => r.Name, StringComparer.OrdinalIgnoreCase).ToList();
        var nested = new HashSet<string>(all.SelectMany(sp => sp.Children.Keys)
            .Where(id => _client.Rooms.TryGetValue(id, out var r)
                && r.Joined && r.IsSpaceRoom));
        var result = new List<(MatrixRoom, int)>();
        var visited = new HashSet<string>();
        void Visit(MatrixRoom space, int depth)
        {
            if (!visited.Add(space.Id)) return;
            result.Add((space, depth));
            foreach (var child in ChildSpacesOf(space, joinedOnly: true))
                Visit(child, depth + 1);
        }
        foreach (var sp in all.Where(sp => !nested.Contains(sp.Id))) Visit(sp, 0);
        foreach (var sp in all) Visit(sp, 0);
        return result;
    }

    // Rail: Home, divider, space tree (Eleflant parity). Avatar
    // image with initial fallback, tooltip full name, selected
    // ring, scrollable. Signature covers everything rendered, so
    // avatar/selection changes rebuild and idle syncs do not.
    private void RebuildSpacesIfChanged()
    {
        var tree = SpaceTree();
        // A drilled-into unjoined subspace is not in the joined
        // tree; ride it along so the rail highlight still shows
        // where we are (Eleflant parity).
        if (_selectedSpaceId != null
            && tree.All(t => t.Space.Id != _selectedSpaceId)
            && _client.Rooms.TryGetValue(_selectedSpaceId, out var drilled)
            && drilled.IsSpaceRoom)
            tree.Add((drilled, 0));
        int HomeUnread() => _client.Rooms.Values
            .Where(r => r.Joined && !r.IsSpaceRoom)
            .Sum(r => r.NotificationCount);
        bool HomeHighlight() => _client.Rooms.Values
            .Any(r => r.Joined && !r.IsSpaceRoom && r.HighlightCount > 0);
        var sig = (_selectedSpaceId ?? "home") + "#" + HomeUnread()
            + (HomeHighlight() ? "!" : "") + "#" + string.Join("|",
            tree.Select(t => $"{t.Space.Id};{t.Depth};{t.Space.Name};{t.Space.AvatarMxc};{SpaceUnread(t.Space)};{SpaceHighlight(t.Space)}"));
        if (sig == _spacesSignature) return;
        _spacesSignature = sig;
        double offset = SpacesScroll.VerticalOffset;
        SpacesRail.Children.Clear();
        SpacesRail.Children.Add(SpaceButton(null, "Home", "⌂", "", 0,
            HomeUnread(), HomeHighlight()));
        SpacesRail.Children.Add(new Border
        {
            Height = 1, Margin = new Thickness(6, 2, 6, 2),
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x4A, 0x3A, 0x5E)),
        });
        foreach (var (sp, depth) in tree)
            SpacesRail.Children.Add(SpaceButton(sp.Id, sp.Name,
                InitialOf(sp.Name), sp.AvatarMxc, depth,
                SpaceUnread(sp), SpaceHighlight(sp)));
        if (offset > 0) DispatcherQueue.TryEnqueue(
            Microsoft.UI.Dispatching.DispatcherQueuePriority.Low,
            () => SpacesScroll.ChangeView(null, offset, null, true));
    }

    private Button SpaceButton(string? id, string name, string initial,
        string avatarMxc, int depth, int unread = 0,
        bool highlight = false)
    {
        bool selected = id == _selectedSpaceId;
        double size = depth == 0 ? 44 : 36; // nested subspaces smaller
        // Eleflant ring, drawn explicitly: white 2.5px circle +
        // #3D2C55 fill around the avatar. Not Button.BorderBrush —
        // the Windows template states override it with the system
        // accent (thin orange bar on the test PC), and the old
        // 52px button was clipped by the 64px rail's padding.
        var grid = new Grid { Width = size + 8, Height = size + 8 };
        grid.Children.Add(new Ellipse
        {
            Width = size + 8, Height = size + 8,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Fill = new SolidColorBrush(selected
                ? Windows.UI.Color.FromArgb(255, 0x3D, 0x2C, 0x55)
                : Microsoft.UI.Colors.Transparent),
        });
        var avatar = new Grid
        {
            Width = size, Height = size,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        avatar.Children.Add(new Border
        {
            CornerRadius = new CornerRadius(size / 2),
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(
                255, 0x6D, 0x4C, 0x9F)),
            Child = new TextBlock
            {
                Text = initial, Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
                FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        });
        // Ellipse + brush over a GUARANTEED-square bitmap (crop
        // thumbnail only, non-square rejected in LoadBitmapAsync):
        // Fill of a square into a square box cannot distort. The
        // old oval/squish was a non-square full-download fallback
        // cached under the crop name. No avatar: initial shows.
        var brush = new ImageBrush { Stretch = Stretch.UniformToFill };
        if (_spaceAvatars.TryGetValue(avatarMxc, out var cached))
            brush.ImageSource = cached;
        avatar.Children.Add(new Ellipse
            { Width = size, Height = size, Fill = brush });
        grid.Children.Add(avatar);
        grid.Children.Add(new Ellipse
        {
            Width = size + 6, Height = size + 6,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Fill = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            Stroke = new SolidColorBrush(selected
                ? Microsoft.UI.Colors.White
                : Microsoft.UI.Colors.Transparent),
            StrokeThickness = 2.5,
        });
        // Unread badge (red on highlight/mention, purple else),
        // count capped so the rail stays narrow.
        if (unread > 0)
            grid.Children.Add(new Border
            {
                Background = new SolidColorBrush(highlight
                    ? Windows.UI.Color.FromArgb(255, 0xE5, 0x48, 0x4D)
                    : Windows.UI.Color.FromArgb(255, 0x8E, 0x6C, 0xC8)),
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(5, 0, 5, 1),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Child = new TextBlock
                {
                    Text = unread > 99 ? "99+" : unread.ToString(),
                    Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
                    FontSize = 10,
                    FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                },
            });
        var b = new Button
        {
            Content = grid, Tag = id,
            Width = size + 8, Height = size + 8,
            Margin = new Thickness(Math.Min(depth * 4, 8), 0, 0, 0),
            HorizontalAlignment = HorizontalAlignment.Left,
            Padding = new Thickness(0),
            CornerRadius = new CornerRadius((size + 8) / 2),
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderBrush = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0),
            UseSystemFocusVisuals = false,
            FocusVisualPrimaryBrush = new SolidColorBrush(Microsoft.UI.Colors.White),
            FocusVisualPrimaryThickness = new Thickness(2),
            FocusVisualSecondaryBrush = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            FocusVisualSecondaryThickness = new Thickness(0),
        };
        ToolTipService.SetToolTip(b, unread > 0
            ? $"{name} — {unread} unread" : name);
        b.Click += Space_Click;
        if (avatarMxc.Length > 0 && brush.ImageSource == null)
            _ = LoadAvatarBrushAsync(avatarMxc, brush);
        return b;
    }

    private async Task LoadAvatarBrushAsync(string mxc, ImageBrush brush)
    {
        try
        {
            if (_spaceAvatars.TryGetValue(mxc, out var cached))
            { brush.ImageSource = cached; return; }
            var bmp = await LoadBitmapAsync(mxc, 96, crop: true);
            if (bmp != null) DispatcherQueue.TryEnqueue(() =>
            { _spaceAvatars[mxc] = bmp; brush.ImageSource = bmp; });
        }
        catch { /* initial fallback stays */ }
    }

    // Narrow layout: under 760px one pane at a time (rooms or
    // timeline, ‹ Rooms returns); panel overlays by shrinking
    // the timeline column. Wide: fixed rail/rooms, panel 340.
    private void Page_SizeChanged(object sender, SizeChangedEventArgs e) =>
        ApplyLayout(e.NewSize.Width);

    private void ApplyLayout(double width)
    {
        if (width <= 0) width = ActualWidth;
        _narrow = width < 760;
        ColRooms.Width = new GridLength(_narrow
            ? (_showRooms
                && Panel.Visibility != Visibility.Visible
                ? Math.Max(240, width - 64) : 0)
            : width < 1100 ? 260 : 320);
        ColMain.Width = _narrow && (_showRooms
                || Panel.Visibility == Visibility.Visible)
            ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        ColPanel.Width = Panel.Visibility == Visibility.Visible
            ? new GridLength(_narrow
                ? Math.Max(240, width - 64) : 340)
            : new GridLength(0);
        RoomsBackButton.Visibility = _narrow && !_showRooms
            ? Visibility.Visible : Visibility.Collapsed;
        // Narrow header: room title must survive beside the
        // action buttons — shrink their padding and drop the
        // room avatar (rail/rooms still identify the room).
        HeaderAvatar.Visibility = _narrow
            ? Visibility.Collapsed : Visibility.Visible;
        var pad = _narrow ? new Thickness(8, 4, 8, 4)
            : new Thickness(14, 7, 14, 7);
        foreach (var b in new[] { ThreadsButton, GalleryButton,
            PinsButton, HeaderCallButton, HeaderSettingsButton })
            b.Padding = pad;
    }

    private void ApplyLayout() => ApplyLayout(ActualWidth);

    private void RoomsBack_Click(object sender, RoutedEventArgs e)
    { _showRooms = true; ApplyLayout(); }

    private void Rooms_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSelection) return;
        if (Rooms.SelectedItem is not RoomVm vm) return;
        if (vm.SectionHeader != null)
        {
            _suppressSelection = true;
            Rooms.SelectedItem = _rooms.FirstOrDefault(
                v => v.Room.Id == _current?.Id);
            _suppressSelection = false;
        }
        else if (vm.Room.IsSpaceRoom) DrillSpace(vm.Room.Id); // nested
        else if (vm.Room.Id != _current?.Id)
            SelectRoom(vm.Room, scrollBottom: true);
    }

    private void SelectRoom(MatrixRoom room, bool scrollBottom)
    {
        _current = room;
        _showRooms = false;
        ApplyLayout();
        if (scrollBottom)
        { _pinnedBottom = true; _forceBottomUntil = DateTime.UtcNow.AddSeconds(3); }
        _client.Subscribe(room.Id);
        UpdateHeader();
        _messages.Clear(); _rowByEvent.Clear();
        UpdateTimeline(forceBottom: scrollBottom);
    }

    private ScrollViewer? TimelineScroller()
    {
        static ScrollViewer? Find(DependencyObject root)
        {
            for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
            {
                var child = VisualTreeHelper.GetChild(root, i);
                if (child is ScrollViewer sv) return sv;
                if (Find(child) is { } found) return found;
            }
            return null;
        }
        return Find(Timeline);
    }

    // Diff by event id: append new, update changed, drop stale.
    // Scroll offset preserved unless already at bottom.
    private void UpdateTimeline(bool forceBottom = false)
    {
        if (_current == null) return;
        var sv = TimelineScroller();
        double offset = sv?.VerticalOffset ?? 0;
        bool atBottom = sv == null || sv.ScrollableHeight - offset < 80;

        // Reaction pills per target: key, count, own?, who.
        var me = _client.Session.UserId;
        var reactionPills = _current.Timeline
            .Where(e => e.Type == "m.reaction" && !e.Redacted
                && e.RelatesTo != null && e.ReactionKey != null)
            .GroupBy(e => e.RelatesTo!)
            .ToDictionary(g => g.Key, g => g
                .GroupBy(e => e.ReactionKey!)
                .Select(k => (Key: k.Key, Count: k.Count(),
                    Own: k.Any(x => x.Sender == me),
                    Who: string.Join(", ", k.Select(x =>
                        RoomVm.NameOf(_current, x.Sender)))))
                .ToList());
        var reactions = reactionPills.ToDictionary(kv => kv.Key,
            kv => string.Join("  ", kv.Value.Select(
                r => $"{r.Key} {r.Count}" + (r.Own ? "*" : ""))));
        var byId = _current.Timeline.ToDictionary(e => e.Id);
        // Edits (m.replace): latest replacement per original,
        // same sender only; the edit event itself hides and the
        // original row shows the new body + "(edited)".
        var edits = new Dictionary<string, MatrixEvent>();
        foreach (var ed in _current.Timeline.Where(e => e.Edited
                     && e.RelatesTo != null && !e.Redacted))
            if (byId.TryGetValue(ed.RelatesTo!, out var orig)
                && orig.Sender == ed.Sender
                && (!edits.TryGetValue(ed.RelatesTo!, out var prev)
                    || ed.Ts >= prev.Ts))
                edits[ed.RelatesTo!] = ed;
        // Main timeline hides reactions, edits, poll
        // responses/ends (folded into the poll card), and thread
        // replies that are not fallback replies (thread view).
        var events = MatrixClient.CollapseCallLines(
            _current.Timeline.Where(e => e.Type != "m.reaction"
            && !e.Edited
            && e.MsgType is not ("m.poll.response" or "m.poll.end")
            && !(e.ThreadRootId != null && !e.ThreadFallback)));
        var threadReplies = _current.Timeline
            .Where(e => e.ThreadRootId != null)
            .GroupBy(e => e.ThreadRootId!)
            .ToDictionary(g => g.Key, g => g.OrderBy(e => e.Ts).ToList());
        // Poll tallies: latest response per sender wins,
        // selections capped at max_selections, responses after
        // the end event do not count.
        var pollEnds = _current.Timeline
            .Where(e => e.MsgType == "m.poll.end" && e.RelatesTo != null)
            .GroupBy(e => e.RelatesTo!)
            .ToDictionary(g => g.Key, g => g.Min(e => e.Ts));
        var pollVotes = new Dictionary<string, Dictionary<string, int>>();
        var pollVoters = new Dictionary<string, int>();
        foreach (var poll in events.Where(e => e.PollAnswers != null))
        {
            var latest = new Dictionary<string, MatrixEvent>();
            foreach (var resp in _current.Timeline.Where(e =>
                         e.MsgType == "m.poll.response"
                         && e.RelatesTo == poll.Id
                         && (!pollEnds.TryGetValue(poll.Id, out var endTs)
                             || e.Ts <= endTs)))
                if (!latest.TryGetValue(resp.Sender, out var prev)
                    || resp.Ts >= prev.Ts)
                    latest[resp.Sender] = resp;
            var counts = poll.PollAnswers!.ToDictionary(a => a.Id, _ => 0);
            foreach (var resp in latest.Values)
                foreach (var sel in (resp.PollSelections ?? new())
                             .Distinct().Take(poll.PollMaxSelections))
                    if (counts.ContainsKey(sel)) counts[sel]++;
            pollVotes[poll.Id] = counts;
            pollVoters[poll.Id] = latest.Count;
        }
        var wanted = new HashSet<string>(events.Select(e => e.Id));
        for (int i = _messages.Count - 1; i >= 0; i--)
            if (!wanted.Contains(_messages[i].EventId))
            { _rowByEvent.Remove(_messages[i].EventId); _messages.RemoveAt(i); }

        var unreadTarget = UnreadTarget(_current);
        var pinnedIds = new HashSet<string>(_current.PinnedEventIds);
        string? prevSender = null; long prevTs = 0;
        DateTime prevDay = DateTime.MinValue;
        for (int i = 0; i < events.Count; i++)
        {
            var e = events[i];
            var sender = RoomVm.NameOf(_current, e.Sender);
            var day = DateTimeOffset.FromUnixTimeMilliseconds(e.Ts)
                .LocalDateTime.Date;
            bool newDay = day != prevDay;
            string dateLabel = !newDay ? ""
                : day == DateTime.Today ? "  Today  "
                : day == DateTime.Today.AddDays(-1) ? "  Yesterday  "
                : "  " + day.ToString(day.Year == DateTime.Today.Year
                    ? "dddd, MMMM d" : "dddd, MMMM d, yyyy") + "  ";
            prevDay = day;
            bool isSystem = e.SystemLabel != null;
            bool grouped = !isSystem && !newDay
                && e.Sender == prevSender && e.Ts - prevTs < 5 * 60_000
                && e.ReplyTo == null;
            prevSender = isSystem ? null : e.Sender; prevTs = e.Ts;
            // Edited body wins; redacted shows the deleted line.
            var rawBody = edits.TryGetValue(e.Id, out var editEv)
                ? editEv.Body : e.Body;
            // Caption text kept; bare filename under media is noise
            // (file/audio tiles carry the filename themselves).
            var body = e.Redacted ? "🗑 Message deleted"
                : e.MsgType is "m.file" or "m.audio"
                    ? e.Filename ?? rawBody
                : e.Mxc != null && RoomVm.IsFilename(rawBody) ? ""
                : rawBody;
            if (edits.ContainsKey(e.Id) && body.Length > 0
                && e.MsgType is "m.text" or "m.notice" or "m.emote" or null)
                body += "  (edited)";
            // Emoticon-only message: the emoji strip is the
            // message; shortcode text would duplicate it.
            var emoticons = EmoticonsFor(_current, e);
            if (emoticons.Count > 0 && body.Length > 0
                && System.Text.RegularExpressions.Regex.Replace(body,
                    ":[A-Za-z0-9_+-]+:", "").Trim().Length == 0)
                body = "";
            // Reply quote: loaded target shows name + preview;
            // unloaded target still quotes (tap loads + jumps).
            var reply = e.ReplyTo == null ? ""
                : byId.TryGetValue(e.ReplyTo, out var target)
                    ? $"↩ {RoomVm.NameOf(_current, target.Sender)}: "
                      + RoomVm.PreviewText(edits.TryGetValue(target.Id,
                            out var targetEdit) ? targetEdit : target)
                    : "↩ Reply to a message not loaded — tap to load it";
            var reacts = reactions.GetValueOrDefault(e.Id, "");
            if (!_rowByEvent.TryGetValue(e.Id, out var row))
            {
                row = new Row { EventId = e.Id, Sender = sender,
                    SenderId = e.Sender };
                _rowByEvent[e.Id] = row;
                _messages.Insert(Math.Min(i, _messages.Count), row);
            }
            else
            {
                int at = _messages.IndexOf(row);
                if (at >= 0 && at != i) _messages.Move(at, i);
            }
            var presenceDot = PresenceDot(e.Sender);
            var header = $"{presenceDot}{sender}  {DateTimeOffset.FromUnixTimeMilliseconds(e.Ts).LocalDateTime:HH:mm}";
            bool unreadStart = unreadTarget != null && e.Id == unreadTarget.Id;
            bool isFile = e.MsgType is "m.file" or "m.audio";
            string fileMeta = string.Join(" · ", new[]
            {
                e.DurationMs > 0 ? FormatDuration(e.DurationMs) : "",
                e.SizeBytes > 0 ? FormatSize(e.SizeBytes) : "",
            }.Where(x => x.Length > 0));
            bool pinned = pinnedIds.Contains(e.Id);
            // Thread root label: loaded replies, or the server
            // count from /threads when more exist unloaded.
            string threadLabel = "";
            int threadCount = Math.Max(
                threadReplies.GetValueOrDefault(e.Id)?.Count ?? 0,
                _current.ThreadCounts.GetValueOrDefault(e.Id));
            if (threadCount > 0)
            {
                var last = threadReplies.GetValueOrDefault(e.Id)
                    ?.LastOrDefault();
                threadLabel = $"🧵 {threadCount} "
                    + (threadCount == 1 ? "reply" : "replies")
                    + (last != null
                        ? $" · last {RoomVm.NameOf(_current, last.Sender)} "
                          + DateTimeOffset.FromUnixTimeMilliseconds(last.Ts)
                              .LocalDateTime.ToString("HH:mm")
                        : "")
                    + " — open thread";
            }
            // Seen-by: other users whose read receipt sits here.
            string seenBy = "";
            if (_current.ReceiptsByEvent.TryGetValue(e.Id, out var readers))
            {
                var others = readers
                    .Where(u => u != _client.Session.UserId && u != e.Sender)
                    .Select(u => RoomVm.NameOf(_current, u)).OrderBy(u => u).ToList();
                if (others.Count > 0)
                    seenBy = "👁 Seen by " + (others.Count <= 6
                        ? string.Join(", ", others)
                        : string.Join(", ", others.Take(6))
                          + $" +{others.Count - 6} more");
            }
            bool isSticker = e.MsgType == "m.sticker";
            string pollQuestion = e.PollAnswers != null
                ? "📊 " + (e.PollQuestion ?? "Poll") : "";
            string pollFooter = "";
            if (e.PollAnswers != null)
            {
                int voters = pollVoters.GetValueOrDefault(e.Id);
                pollFooter = $"{voters} voter{(voters == 1 ? "" : "s")}"
                    + (pollEnds.ContainsKey(e.Id) ? " · poll ended" : "")
                    + (e.PollUndisclosed && !pollEnds.ContainsKey(e.Id)
                        ? " · results hidden until it ends" : "")
                    + " · voting disabled while sending is disabled";
            }
            // Media placeholder/player aspect: fit 420x320 (Eleflant parity),
            // never upscale past intrinsic size.
            (double W, double H) Fit(int w, int h, double maxW, double maxH)
            {
                if (w <= 0 || h <= 0) return (Math.Min(maxW, 420), 236);
                double scale = Math.Min(Math.Min(maxW / w, maxH / h), 1.0);
                return (Math.Max(48, w * scale), Math.Max(32, h * scale));
            }
            // Cap to the visible timeline width (avatar + margins
            // + padding): a fixed box clipped when the panel
            // was open or the window narrow.
            double mediaMaxW = Timeline.ActualWidth <= 0 ? 420
                : Math.Max(160,
                    Math.Min(420, Timeline.ActualWidth - 96));
            var (thumbW, thumbH) = Fit(e.MediaW, e.MediaH, mediaMaxW, 320);
            var (videoW, videoH) = Fit(e.MediaW, e.MediaH, mediaMaxW, 320);
            string metaSuffix = fileMeta.Length > 0
                ? $" ({fileMeta})" : "";
            if (row.Header != header || row.Body != body || row.Reply != reply
                || row.Reactions != reacts || row.Grouped != grouped
                || row.UnreadStart != unreadStart || row.IsFile != isFile
                || row.Pinned != pinned || row.ThreadLabel != threadLabel
                || row.SeenBy != seenBy || row.IsSticker != isSticker
                || row.IsSpoiler != e.Spoiler
                || row.SpoilerReason != e.SpoilerReason
                || row.PollQuestion != pollQuestion
                || row.PollFooter != pollFooter
                || row.DateLabel != dateLabel
                || row.SystemLabel != (e.SystemLabel ?? "")
                || row.FileMeta != fileMeta
                || row.MetaSuffix != metaSuffix
                || row.ThumbW != thumbW || row.ThumbH != thumbH)
            {
                row.Header = header; row.Body = body; row.Reply = reply;
                row.ReplyTargetId = e.ReplyTo;
                row.Reactions = reacts; row.Grouped = grouped;
                row.UnreadStart = unreadStart; row.IsFile = isFile;
                row.IsAudio = e.MsgType == "m.audio";
                row.FileMeta = fileMeta; row.MetaSuffix = metaSuffix;
                row.Pinned = pinned; row.ThreadLabel = threadLabel;
                row.SeenBy = seenBy; row.IsSticker = isSticker;
                row.IsSpoiler = e.Spoiler;
                row.SpoilerReason = e.SpoilerReason;
                row.PollQuestion = pollQuestion;
                row.PollFooter = pollFooter;
                row.DateLabel = dateLabel;
                row.SystemLabel = e.SystemLabel ?? "";
                row.ThumbW = thumbW; row.ThumbH = thumbH;
                row.VideoW = Math.Max(videoW, 320);
                row.VideoH = row.VideoW * (videoH / Math.Max(videoW, 1));
                row.ThumbPlaceholder = e.MsgType switch
                {
                    "m.video" => "🎬", "m.file" => "📎",
                    "m.audio" => "🎵", _ => "🖼",
                };
                // Reaction pills rebuilt with the row refresh.
                row.ReactionPills.Clear();
                if (reactionPills.TryGetValue(e.Id, out var pills))
                    foreach (var pill in pills)
                        row.ReactionPills.Add(new ReactionVm
                        {
                            Label = $"{pill.Key} {pill.Count}",
                            Own = pill.Own,
                            Tip = pill.Who,
                        });
                row.Refresh();
            }
            // Poll answer rows with vote bars (undisclosed polls
            // hide counts until ended, per MSC3381).
            if (e.PollAnswers != null)
            {
                var counts = pollVotes.GetValueOrDefault(e.Id)
                    ?? new Dictionary<string, int>();
                int total = counts.Values.Sum();
                bool hide = e.PollUndisclosed
                    && !pollEnds.ContainsKey(e.Id);
                if (row.PollAnswers.Count != e.PollAnswers.Count)
                {
                    row.PollAnswers.Clear();
                    foreach (var a in e.PollAnswers)
                        row.PollAnswers.Add(new PollAnswerVm { Text = a.Text });
                }
                for (int a = 0; a < e.PollAnswers.Count; a++)
                {
                    int n = counts.GetValueOrDefault(e.PollAnswers[a].Id);
                    int pct = total > 0 ? (int)Math.Round(100.0 * n / total) : 0;
                    var vm = row.PollAnswers[a];
                    var bar = hide ? "" : new string('█', pct / 5)
                        + new string('░', 20 - pct / 5);
                    var count = hide ? "results hidden"
                        : $"{n} vote{(n == 1 ? "" : "s")} · {pct}%";
                    if (vm.Bar != bar || vm.Count != count)
                    { vm.Bar = bar; vm.Count = count; vm.Refresh(); }
                }
            }
            // Custom emoji strip, rebuilt only when the set changes.
            var emojiSig = string.Join("|", emoticons.Select(x => x.Mxc));
            if (row.EmojiSignature != emojiSig)
            {
                row.EmojiSignature = emojiSig;
                row.EmojiItems.Clear();
                foreach (var (mxc, alt) in emoticons.Take(24))
                {
                    var vm = new EmojiVm { Mxc = mxc, Label = alt };
                    row.EmojiItems.Add(vm);
                    _ = LoadEmojiAsync(vm);
                }
                row.Refresh();
            }
            if (e.MsgType is "m.video" or "m.audio" or "m.file"
                && e.MediaMxc != null && row.MediaMxc != e.MediaMxc)
            {
                row.MediaMxc = e.MediaMxc;
                row.IsPlayable = e.MsgType is "m.video" or "m.audio";
                row.MediaName = e.Filename ?? e.Body;
                row.FileJson = e.FileJson;
                row.Refresh();
            }
            if (row.Undecryptable != (e.DecryptError != null)
                || row.EncryptedSessionId != e.EncryptedSessionId)
            {
                row.Undecryptable = e.DecryptError != null;
                row.EncryptedSessionId = e.EncryptedSessionId;
                row.EncryptedSenderKey = e.EncryptedSenderKey;
                row.Refresh();
            }
            // Encrypted image/sticker without thumbnail_file: the
            // file itself decrypts locally as its own thumbnail.
            row.ThumbFileJson = e.ThumbFileJson
                ?? (e.MsgType is "m.image" or "m.sticker"
                    ? e.FileJson : null);
            if (e.Mxc != null && !row.ThumbRequested)
            { row.ThumbRequested = true; row.ThumbMxc = e.Mxc;
              _ = LoadThumbAsync(e.Mxc, row); }
            // Link preview card for the first URL (preview_url).
            if (e.FirstUrl != null && !row.LinkRequested
                && !row.SpoilerHidden)
            {
                row.LinkRequested = true;
                row.LinkUrl = e.FirstUrl;
                _ = LoadLinkPreviewAsync(row, e.FirstUrl);
            }
            // User avatar: m.room.member avatar_url, circular crop,
            // initial fallback when absent/failed.
            var senderMxc = _client.UserAvatars.GetValueOrDefault(e.Sender, "");
            if (row.SenderAvatarMxc != senderMxc)
            {
                row.SenderAvatarMxc = senderMxc;
                row.SenderAvatar = null;
                if (senderMxc.Length > 0) _ = LoadSenderAvatarAsync(row, senderMxc);
            }
        }
        // Presence for recent senders (bounded + cached in the
        // client); a change re-renders dots and the header line.
        var room = _current;
        _ = _client.FetchPresenceAsync(events.TakeLast(40)
            .Select(e => e.Sender).Append(_client.Session.UserId))
            .ContinueWith(t =>
            {
                if (t.Status == TaskStatus.RanToCompletion && t.Result)
                    DispatcherQueue.TryEnqueue(() =>
                    {
                        if (_current == room) { UpdateTimeline(); UpdateHeader(); }
                    });
            }, TaskScheduler.Default);
        if (forceBottom) _pinnedBottom = true;
        if (_messages.Count > 0 && (forceBottom || atBottom || _pinnedBottom))
            QueueScrollToBottom();
        else if (!_loadingOlder && sv != null && offset > 0)
            DispatcherQueue.TryEnqueue(() => sv.ChangeView(null, offset, null, true));
        UpdateJumpButtons();
    }

    // ScrollIntoView lands short: row heights (reply quote, media)
    // settle after layout. Scroll the viewer to max after layout,
    // twice, only while pinned to bottom.
    private void QueueScrollToBottom()
    {
        // Room switch: rows/virtualization settle over several layout
        // passes; keep forcing until the force window expires.
        void Pass(int left) => DispatcherQueue.TryEnqueue(
            Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (!_pinnedBottom && DateTime.UtcNow > _forceBottomUntil) return;
            var sv = TimelineScroller();
            if (sv == null) return;
            HookScroller(sv);
            if (_messages.Count > 0) Timeline.ScrollIntoView(_messages[^1]);
            sv.UpdateLayout();
            sv.ChangeView(null, sv.ScrollableHeight, null, true);
            if (left > 0) Pass(left - 1);
        });
        Pass(3);
    }

    private void HookScroller(ScrollViewer sv)
    {
        if (ReferenceEquals(_scroller, sv)) return;
        _scroller = sv;
        sv.ViewChanged += (_, _) =>
        {
            // Programmatic room-switch scroll must not unpin itself;
            // Back-restore scroll must not rewrite the restored pin.
            if (DateTime.UtcNow <= _forceBottomUntil) _pinnedBottom = true;
            else if (DateTime.UtcNow > _restoringUntil)
                _pinnedBottom = sv.ScrollableHeight - sv.VerticalOffset < 80;
            var bottomVis = sv.ScrollableHeight - sv.VerticalOffset > 600
                ? Visibility.Visible : Visibility.Collapsed;
            if (JumpBottom.Visibility != bottomVis)
                JumpBottom.Visibility = bottomVis;
            if (sv.VerticalOffset < 250
                && DateTime.UtcNow > _restoringUntil) _ = LoadOlderAsync();
        };
        sv.SizeChanged += (_, _) => { if (_pinnedBottom) QueueScrollToBottom(); };
    }

    private static string FormatDuration(long ms)
    {
        var t = TimeSpan.FromMilliseconds(ms);
        return t.TotalHours >= 1
            ? $"{(int)t.TotalHours}:{t.Minutes:00}:{t.Seconds:00}"
            : $"{t.Minutes}:{t.Seconds:00}";
    }

    private static string FormatSize(long bytes) => bytes switch
    {
        >= 1 << 20 => $"{bytes / 1048576.0:0.0} MiB",
        >= 1 << 10 => $"{bytes / 1024.0:0.0} KiB",
        _ => $"{bytes} B",
    };

    // Reply quote tap: jump to the replied-to message, loading
    // context from the server when it is not in the timeline.
    private void ReplyQuote_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row || _current == null
            || row.ReplyTargetId == null) return;
        var target = _current.Timeline.FirstOrDefault(
            x => x.Id == row.ReplyTargetId)
            ?? new MatrixEvent(row.ReplyTargetId, "", "m.room.message",
                "", null, 0, null, null, null);
        JumpToEvent(_current, target);
    }

    private void ShowLoadOlder(string text, bool spinning)
    {
        LoadOlderText.Text = text;
        LoadOlderRing.IsActive = spinning;
        LoadOlderRing.Visibility = spinning
            ? Visibility.Visible : Visibility.Collapsed;
        LoadOlderBar.Visibility = Visibility.Visible;
        if (!spinning)
            _ = Task.Delay(2500).ContinueWith(_ =>
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (!_loadingOlder)
                        LoadOlderBar.Visibility = Visibility.Collapsed;
                }));
    }

    private async Task LoadOlderAsync()
    {
        if (_loadingOlder || _current == null) return;
        if (string.IsNullOrEmpty(_current.PrevBatch))
        {
            ShowLoadOlder("Start of history", spinning: false);
            return;
        }
        var room = _current;
        var sv = TimelineScroller();
        double oldHeight = sv?.ScrollableHeight ?? 0;
        double oldOffset = sv?.VerticalOffset ?? 0;
        _loadingOlder = true;
        ShowLoadOlder("Loading older messages…", spinning: true);
        try
        {
            int added = await _client.LoadOlderAsync(room);
            if (_current != room) return;
            if (added == 0)
            {
                ShowLoadOlder("Start of history", spinning: false);
                return;
            }
            _pinnedBottom = false;
            UpdateTimeline();
            if (string.IsNullOrEmpty(room.PrevBatch))
                ShowLoadOlder("Start of history", spinning: false);
            else LoadOlderBar.Visibility = Visibility.Collapsed;
            DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
            {
                var sv2 = TimelineScroller();
                if (sv2 == null) return;
                sv2.UpdateLayout();
                // Anchor: keep the previously-top message in place.
                sv2.ChangeView(null, oldOffset + (sv2.ScrollableHeight - oldHeight), null, true);
            });
        }
        catch (Exception ex)
        {
            ShowLoadOlder("Load older failed: " + HumanError(ex),
                spinning: false);
            SetStatus("load older failed: " + HumanError(ex));
        }
        finally { _loadingOlder = false; }
    }

    private async Task LoadSenderAvatarAsync(Row row, string mxc)
    {
        try
        {
            if (_spaceAvatars.TryGetValue(mxc, out var cached))
            { row.SenderAvatar = cached; return; }
            var bmp = await LoadBitmapAsync(mxc, 96, crop: true);
            if (bmp != null) DispatcherQueue.TryEnqueue(() =>
            {
                _spaceAvatars[mxc] = bmp;
                if (row.SenderAvatarMxc == mxc) row.SenderAvatar = bmp;
            });
        }
        catch { row.SenderAvatarMxc = "\0"; }
    }

    private async Task LoadThumbAsync(string mxc, Row row)
    {
        try
        {
            // Hidden spoiler: 24px decode upscaled = blurred;
            // reveal reloads at full size.
            // 800x600 request/decode (Eleflant parity): display
            // caps at 420 wide, so this stays sharp at 2x DPI
            // instead of upscaling a 440px thumbnail.
            var bmp = await LoadBitmapAsync(mxc,
                row.SpoilerHidden ? 24 : row.IsSticker ? 360 : 800,
                fileJson: row.ThumbFileJson,
                height: row.SpoilerHidden || row.IsSticker ? 0 : 600);
            if (bmp != null) DispatcherQueue.TryEnqueue(() =>
                { row.Thumb = bmp; row.ThumbFailed = false;
                  if (_pinnedBottom) QueueScrollToBottom(); });
            else { row.ThumbRequested = false; row.ThumbFailed = true; }
        }
        catch { row.ThumbRequested = false; row.ThumbFailed = true; }
    }

    private void RetryThumb_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row || row.ThumbMxc == null)
            return;
        row.ThumbFailed = false; row.ThumbRequested = true;
        _ = LoadThumbAsync(row.ThumbMxc, row);
    }


    // Custom emoji for a message: formatted_body emoticons, else
    // :shortcode: resolved through the room image pack.
    private static List<(string Mxc, string Alt)> EmoticonsFor(
        MatrixRoom room, MatrixEvent e)
    {
        if (e.Emoticons is { Count: > 0 }) return e.Emoticons;
        var found = new List<(string, string)>();
        if (room.Emotes.Count == 0) return found;
        foreach (System.Text.RegularExpressions.Match m in
            System.Text.RegularExpressions.Regex.Matches(e.Body,
                ":([A-Za-z0-9_+-]+):"))
            if (room.Emotes.TryGetValue(m.Groups[1].Value, out var mxc))
                found.Add((mxc, m.Value));
        return found;
    }

    private string PresenceDot(string userId) =>
        _client.Presence.TryGetValue(userId, out var p)
            ? p.State switch
            {
                "online" => "🟢 ",
                "unavailable" => "🟡 ",
                _ => "⚪ ",
            }
            : "";

    private async Task LoadEmojiAsync(EmojiVm vm)
    {
        try
        {
            var bmp = await LoadBitmapAsync(vm.Mxc, 96);
            if (bmp != null) DispatcherQueue.TryEnqueue(() => vm.Image = bmp);
        }
        catch { /* shortcode label stays */ }
    }

    private async Task LoadLinkPreviewAsync(Row row, string url)
    {
        try
        {
            var preview = await _client.FetchLinkPreviewAsync(url);
            if (preview == null) return;
            DispatcherQueue.TryEnqueue(() =>
            {
                row.LinkTitle = preview.Title.Length > 0
                    ? preview.Title : preview.SiteName;
                row.LinkDescription = preview.Description;
                row.Refresh();
                if (_pinnedBottom) QueueScrollToBottom();
            });
            if (preview.ImageMxc != null)
            {
                var bmp = await LoadBitmapAsync(preview.ImageMxc, 800, height: 600);
                if (bmp != null) DispatcherQueue.TryEnqueue(() =>
                {
                    row.LinkThumb = bmp;
                    if (_pinnedBottom) QueueScrollToBottom();
                });
            }
        }
        catch { /* no card */ }
    }

    private async void LinkPreview_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row
            || row.LinkUrl.Length == 0) return;
        try { await Windows.System.Launcher.LaunchUriAsync(new Uri(row.LinkUrl)); }
        catch { SetStatus("couldn't open link"); }
    }

    // Spoiler reveal: unhide text, load the full-size media
    // (the hidden thumb was a tiny pixelated decode).
    private void RevealSpoiler_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row) return;
        row.SpoilerRevealed = true;
        row.Refresh();
        if (row.ThumbMxc != null)
        {
            row.ThumbRequested = true;
            _ = LoadThumbAsync(row.ThumbMxc, row);
        }
        if (_current?.Timeline.FirstOrDefault(x => x.Id == row.EventId)
                is { FirstUrl: { } url } && !row.LinkRequested)
        {
            row.LinkRequested = true;
            row.LinkUrl = url;
            _ = LoadLinkPreviewAsync(row, url);
        }
    }

    // ---- Threads (read-only; sending disabled) ----
    private void Thread_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row || _current == null)
            return;
        var root = _current.Timeline.FirstOrDefault(x => x.Id == row.EventId);
        if (root != null) _ = OpenThreadAsync(_current, root);
    }

    private void Threads_Click(object sender, RoutedEventArgs e) =>
        _ = LoadThreadsAsync();

    private async Task LoadThreadsAsync()
    {
        var room = _current;
        if (room == null)
        {
            ShowPanel("🧵 Threads", new UIElement[]
                { Text("Select a room to see its threads.") }, "threads");
            return;
        }
        ShowPanel("🧵 Threads", new UIElement[]
            { Text($"Loading threads in {room.Name}…") }, "threads");
        var roots = await _client.FetchThreadsAsync(room);
        if (_panelKind != "threads" || _current != room) return;
        var body = new List<UIElement>
        {
            Text(roots.Count == 0
                ? $"No threads in {room.Name} yet."
                : $"{roots.Count} thread{(roots.Count == 1 ? "" : "s")} in {room.Name} · newest activity first"),
        };
        foreach (var root in roots)
        {
            int count = Math.Max(room.Timeline.Count(
                    x => x.ThreadRootId == root.Id),
                room.ThreadCounts.GetValueOrDefault(root.Id));
            var btn = new Button
            {
                Content = $"🧵 {RoomVm.NameOf(room, root.Sender)}: {RoomVm.PreviewText(root)}\n"
                    + $"{count} repl{(count == 1 ? "y" : "ies")} · "
                    + DateTimeOffset.FromUnixTimeMilliseconds(root.Ts)
                        .LocalDateTime.ToString("MMM d HH:mm"),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
            };
            var captured = root;
            btn.Click += (_, _) => _ = OpenThreadAsync(room, captured);
            body.Add(btn);
        }
        body.Add(Text("Read-only: replying in threads is disabled "
            + "while sending is disabled."));
        ShowPanel("🧵 Threads", body, "threads");
        UpdateTimeline(); // counts may have landed
    }

    private async Task OpenThreadAsync(MatrixRoom room, MatrixEvent root,
        string? highlightEventId = null)
    {
        ShowPanel("🧵 Thread", new UIElement[]
            { Text("Loading thread…") }, "thread");
        if (!room.Timeline.Any(x => x.Id == root.Id))
            await _client.EnsureEventAsync(room, root.Id);
        var replies = await _client.FetchThreadRepliesAsync(room, root.Id);
        if (_panelKind != "thread") return;
        var body = new List<UIElement>();
        var back = new Button { Content = "← All threads" };
        back.Click += (_, _) => _ = LoadThreadsAsync();
        body.Add(back);
        body.Add(ThreadRow(room, root, isRoot: true,
            highlight: root.Id == highlightEventId));
        foreach (var reply in replies)
            body.Add(ThreadRow(room, reply, isRoot: false,
                highlight: reply.Id == highlightEventId));
        if (replies.Count == 0)
            body.Add(Text("No replies loaded for this thread."));
        body.Add(Text("Read-only: replying in threads is disabled "
            + "while sending is disabled."));
        ShowPanel("🧵 Thread", body, "thread");
        if (_current == room) UpdateTimeline();
    }

    private Border ThreadRow(MatrixRoom room, MatrixEvent ev, bool isRoot,
        bool highlight = false)
    {
        var lines = new StackPanel { Spacing = 2 };
        lines.Children.Add(new TextBlock
        {
            Text = $"{PresenceDot(ev.Sender)}{RoomVm.NameOf(room, ev.Sender)}  "
                + DateTimeOffset.FromUnixTimeMilliseconds(ev.Ts)
                    .LocalDateTime.ToString("MMM d HH:mm")
                + (isRoot ? "  · thread root" : "")
                + (highlight ? "  ◀ jumped here" : ""),
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0xC9, 0xA7, 0xEB)),
            TextWrapping = TextWrapping.Wrap,
        });
        var text = ev.Type == "m.room.encrypted" ? "🔒 " + (ev.DecryptError ?? "Encrypted message")
            : ev.MsgType == "m.sticker" ? "🏷 Sticker: " + ev.Body
            : ev.PollQuestion != null ? "📊 " + ev.PollQuestion
            : ev.Spoiler ? "🫣 Spoiler message (open in timeline to reveal)"
            : ev.Body;
        lines.Children.Add(new TextBlock
        {
            Text = text, TextWrapping = TextWrapping.Wrap,
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0xF1, 0xEA, 0xF9)),
        });
        if (ev.Mxc != null && !ev.Spoiler
            && ev.MsgType is "m.audio" or "m.file"
            && (ev.MediaMxc == null || ev.Mxc == ev.MediaMxc))
            lines.Children.Add(new TextBlock
            {
                Text = (ev.MsgType == "m.audio" ? "🎵 " : "📎 ")
                    + (ev.Filename ?? ev.Body),
                TextWrapping = TextWrapping.Wrap,
            });
        else if (ev.Mxc != null && !ev.Spoiler)
        {
            var img = new Image
            {
                MaxWidth = 260, MaxHeight = 200,
                Stretch = Stretch.Uniform,
                HorizontalAlignment = HorizontalAlignment.Left,
            };
            lines.Children.Add(img);
            var mxc = ev.Mxc;
            _ = LoadBitmapAsync(mxc, 440).ContinueWith(t =>
            {
                if (t.Status == TaskStatus.RanToCompletion
                    && t.Result != null)
                    DispatcherQueue.TryEnqueue(() => img.Source = t.Result);
            }, TaskScheduler.Default);
        }
        var jump = new Button { Content = "Jump to message" };
        jump.Click += (_, _) => JumpToEvent(room, ev);
        lines.Children.Add(jump);
        return new Border
        {
            Background = new SolidColorBrush(highlight
                ? Windows.UI.Color.FromArgb(255, 0x5B, 0x3A, 0x8C)
                : isRoot
                ? Windows.UI.Color.FromArgb(255, 0x3D, 0x2C, 0x55)
                : Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30)),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 10, 12, 10),
            Child = lines,
        };
    }

    // ---- Media gallery (loaded timeline, load-older extends) ----
    private void Gallery_Click(object sender, RoutedEventArgs e) =>
        RenderGallery();

    private void RenderGallery(string? banner = null)
    {
        var room = _current;
        if (room == null)
        {
            ShowPanel("🖼 Media gallery", new UIElement[]
                { Text("Select a room to see its media.") }, "gallery");
            return;
        }
        var media = room.Timeline
            .Where(e => e.Mxc != null && !e.Redacted && !e.Edited
                && e.MsgType is "m.image" or "m.video" or "m.file"
                    or "m.sticker" or "m.audio")
            .OrderByDescending(e => e.Ts).ToList();
        var body = new List<UIElement>
        {
            Text(media.Count == 0
                ? $"No media in the loaded history of {room.Name}."
                : $"{media.Count} media item{(media.Count == 1 ? "" : "s")} in loaded history · newest first · tap to jump"),
        };
        if (banner != null) body.Add(Text(banner));
        // 3-column thumbnail grid; spoiler media stays obscured
        // (tiny pixelated decode + 🫣) until revealed in timeline.
        for (int i = 0; i < media.Count; i += 3)
        {
            var grid = new Grid { ColumnSpacing = 6 };
            for (int c = 0; c < 3; c++)
                grid.ColumnDefinitions.Add(new ColumnDefinition
                    { Width = new GridLength(1, GridUnitType.Star) });
            for (int c = 0; c < 3 && i + c < media.Count; c++)
            {
                var ev = media[i + c];
                var cell = new StackPanel { Spacing = 2 };
                // Uniform, not UniformToFill: fill cropped the
                // top/bottom off every non-cell-aspect item.
                var img = new Image
                {
                    Height = 84, Stretch = Stretch.Uniform,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    Opacity = ev.Spoiler ? 0.35 : 1.0,
                };
                // Audio/file (and posterless video) have no image
                // thumbnail: Mxc is the media itself. Loading it
                // as a bitmap left a blank/broken cell; show a
                // glyph tile instead. A real thumbnail differs
                // from MediaMxc (info.thumbnail_url/_file).
                bool hasThumb = ev.MsgType is "m.image" or "m.sticker"
                    || (ev.MediaMxc != null && ev.Mxc != ev.MediaMxc);
                if (hasThumb) cell.Children.Add(img);
                else cell.Children.Add(new TextBlock
                {
                    Text = ev.MsgType switch
                    {
                        "m.audio" => "🎵", "m.file" => "📎",
                        "m.video" => "🎬", _ => "🖼",
                    },
                    FontSize = 40, Height = 84,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                    Opacity = ev.Spoiler ? 0.35 : 1.0,
                });
                cell.Children.Add(new TextBlock
                {
                    Text = (ev.Spoiler ? "🫣 " : "")
                        + (ev.MsgType switch
                        {
                            "m.video" => "🎬 ",
                            "m.file" => "📎 ",
                            "m.audio" => "🎵 ",
                            "m.sticker" => "🏷 ",
                            _ => "🖼 ",
                        })
                        + DateTimeOffset.FromUnixTimeMilliseconds(ev.Ts)
                            .LocalDateTime.ToString("MMM d"),
                    FontSize = 11,
                    Foreground = new SolidColorBrush(
                        Windows.UI.Color.FromArgb(255, 0xB9, 0xA8, 0xCC)),
                });
                var btn = new Button
                {
                    Content = cell, Padding = new Thickness(4),
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                };
                ToolTipService.SetToolTip(btn,
                    $"{RoomVm.NameOf(room, ev.Sender)}: {RoomVm.PreviewText(ev)}");
                var captured = ev;
                btn.Click += (_, _) => JumpToEvent(room, captured,
                    msg => RenderGallery(msg));
                Grid.SetColumn(btn, c);
                grid.Children.Add(btn);
                if (!hasThumb) continue;
                var mxc = ev.Mxc!;
                int width = ev.Spoiler ? 24 : 220;
                _ = LoadBitmapAsync(mxc, width, fileJson:
                    ev.ThumbFileJson ?? ev.FileJson).ContinueWith(t =>
                {
                    if (t.Status == TaskStatus.RanToCompletion
                        && t.Result != null)
                        DispatcherQueue.TryEnqueue(() => img.Source = t.Result);
                }, TaskScheduler.Default);
            }
            body.Add(grid);
        }
        if (!string.IsNullOrEmpty(room.PrevBatch))
        {
            var older = new Button
            {
                Content = "Load older media",
                HorizontalAlignment = HorizontalAlignment.Stretch,
            };
            older.Click += async (_, _) =>
            {
                older.IsEnabled = false;
                older.Content = "Loading…";
                await LoadOlderAsync();
                if (_panelKind == "gallery") RenderGallery();
            };
            body.Add(older);
        }
        else if (media.Count > 0)
            body.Add(Text("Start of loaded history."));
        ShowPanel("🖼 Media gallery", body, "gallery");
    }

    private async void PlayVideo_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row || row.MediaMxc == null
            || row.Playing || row.VideoPath != null) return;
        // Busy state on the button itself; duplicate taps ignored
        // (Playing guard + disabled button).
        row.Playing = true;
        SetStatus(row.IsAudio ? "downloading audio…" : "downloading video…");
        try
        {
            var file = await _client.DownloadAsync(row.MediaMxc, row.MediaName, row.FileJson);
            if (file == null)
            {
                SetStatus((row.IsAudio ? "audio" : "video")
                    + " download failed — tap to retry");
                return;
            }
            SetStatus(SyncedLine(), transient: false);
            row.VideoPath = file;
        }
        finally { row.Playing = false; }
    }

    private void UpdateJumpButtons()
    {
        var vis = _current is { NotificationCount: > 0 }
            ? Visibility.Visible : Visibility.Collapsed;
        if (JumpUnread.Visibility != vis) JumpUnread.Visibility = vis;
        if (_current != null)
            JumpUnread.Content = $"↑ Unread ({_current.NotificationCount})";
    }

    private void JumpBottom_Click(object sender, RoutedEventArgs e)
    { _pinnedBottom = true; QueueScrollToBottom(); }

    private void JumpUnread_Click(object sender, RoutedEventArgs e)
    {
        if (_current == null) return;
        var target = UnreadTarget(_current);
        if (target != null && _rowByEvent.TryGetValue(target.Id, out var row))
        { _pinnedBottom = false; Timeline.ScrollIntoView(row); SetStatus("jumped to first unread"); }
        else SetStatus("unread marker not in loaded timeline");
    }

    public static MatrixEvent? UnreadTarget(MatrixRoom room)
    {
        var msgs = room.Timeline.Where(e => e.Type != "m.reaction"
            && e.MsgType is not ("m.poll.response" or "m.poll.end")
            && !(e.ThreadRootId != null && !e.ThreadFallback)).ToList();
        if (room.ReadReceiptEventId != null)
        {
            var i = msgs.FindIndex(e => e.Id == room.ReadReceiptEventId);
            if (i >= 0 && i + 1 < msgs.Count) return msgs[i + 1];
        }
        return room.NotificationCount > 0 && msgs.Count > 0
            ? msgs[Math.Max(0, msgs.Count - room.NotificationCount)] : null;
    }

    // Jump with visible outcome: success highlights the row and
    // says so; failure says why and runs onFailure (inbox/pins
    // panel reopens with its banner) instead of silently landing
    // nowhere. Context around the target is fetched from the
    // server (/context via EnsureEventAsync) when it is not in
    // the loaded timeline. A successful jump pushes where the
    // user was (room + scroll + space filter) for Back.
    private async void JumpToEvent(MatrixRoom room, MatrixEvent ev,
        Action<string>? onFailure = null)
    {
        var sv = TimelineScroller();
        var origin = _current == null ? null : new NavEntry(
            _current.Id,
            sv == null ? 0 : sv.ScrollableHeight - sv.VerticalOffset,
            _pinnedBottom, _selectedSpaceId);
        Panel.Visibility = Visibility.Collapsed;
        _panelKind = "";
        _showRooms = false; // narrow: jump lands on timeline pane
        ApplyLayout();
        SetStatus("jumping…");
        // An edit has no row of its own; jump to its original.
        string targetId = ev.Edited && ev.RelatesTo != null
            ? ev.RelatesTo : ev.Id;
        bool ensured;
        try { ensured = await _client.EnsureEventAsync(room, targetId); }
        catch (Exception ex)
        {
            SetStatus("jump failed: " + HumanError(ex));
            onFailure?.Invoke(Status.Text);
            return;
        }
        if (!ensured)
        {
            SetStatus("jump failed: message not loadable from server");
            onFailure?.Invoke(Status.Text);
            return;
        }
        if (_current?.Id != room.Id)
        {
            var vm = _rooms.FirstOrDefault(v => v.Room.Id == room.Id);
            if (vm != null)
            {
                _suppressSelection = true;
                Rooms.SelectedItem = vm;
                _suppressSelection = false;
            }
            _forceBottomUntil = DateTime.MinValue;
            SelectRoom(room, scrollBottom: false);
        }
        else UpdateTimeline();
        _pinnedBottom = false;
        // Refresh from the merged timeline: /context may have
        // supplied thread relation the gallery copy lacked.
        var target = room.Timeline.FirstOrDefault(e => e.Id == targetId)
            ?? ev;
        if (target.ThreadRootId != null && !target.ThreadFallback)
        {
            // Thread replies have no main-timeline row, so the
            // row lookup below always failed ("message not in
            // loaded timeline") even though the event was
            // loaded. Context-fetch around it, then land in
            // the thread view with the reply highlighted.
            try
            {
                await _client.EnsureEventAsync(room, targetId,
                    force: true);
                await _client.EnsureEventAsync(room,
                    target.ThreadRootId);
            }
            catch { /* thread view still shows loaded replies */ }
            var root = room.Timeline.FirstOrDefault(
                e => e.Id == target.ThreadRootId);
            if (root != null)
            {
                if (origin != null) _backStack.Add(origin);
                UpdateBackButton();
                SetStatus($"jumped to thread in {room.Name}"
                    + " · ← Back returns");
                await OpenThreadAsync(room, root,
                    highlightEventId: targetId);
                return;
            }
        }
        if (!_rowByEvent.ContainsKey(targetId))
        {
            // Loaded copy but no row (stale sync replace, edit
            // fold): force one /context fetch and rebuild.
            try
            {
                if (await _client.EnsureEventAsync(room, targetId,
                        force: true))
                    UpdateTimeline();
            }
            catch { /* fall through to honest failure */ }
        }
        if (_rowByEvent.TryGetValue(targetId, out var row))
        {
            if (origin != null
                && !(origin.RoomId == room.Id && _backStack.Count > 0
                    && _backStack[^1] == origin))
            {
                _backStack.Add(origin);
                if (_backStack.Count > 20) _backStack.RemoveAt(0);
                UpdateBackButton();
            }
            Timeline.ScrollIntoView(row, ScrollIntoViewAlignment.Leading);
            foreach (var r in _messages) r.Highlight = r == row;
            SetStatus($"jumped to message in {room.Name} · ← Back returns");
            _ = Task.Delay(3000).ContinueWith(_ =>
                DispatcherQueue.TryEnqueue(() => row.Highlight = false));
        }
        else
        {
            SetStatus("jump failed: message not in loaded timeline");
            onFailure?.Invoke(Status.Text);
        }
    }

    private void UpdateBackButton() => BackButton.Visibility =
        _backStack.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

    // Back from a jump: prior room, prior space filter, prior
    // scroll offset (or bottom, when that is where the user was).
    private void Back_Click(object sender, RoutedEventArgs e)
    {
        if (_backStack.Count == 0) return;
        var entry = _backStack[^1];
        _backStack.RemoveAt(_backStack.Count - 1);
        UpdateBackButton();
        if (!_client.Rooms.TryGetValue(entry.RoomId, out var room))
        { SetStatus("back failed: room no longer available"); return; }
        if (_selectedSpaceId != entry.SpaceId)
        {
            _selectedSpaceId = entry.SpaceId;
            _spaceStack = new List<string?>();
            _client.SubscribeSpace(entry.SpaceId);
            _spacesSignature = "";
        }
        Refresh(_client.Rooms.Keys.ToList());
        var vm = _rooms.FirstOrDefault(v => v.Room.Id == room.Id);
        if (vm != null)
        {
            _suppressSelection = true;
            Rooms.SelectedItem = vm;
            _suppressSelection = false;
        }
        if (_current?.Id != room.Id) SelectRoom(room, scrollBottom: false);
        else UpdateTimeline();
        foreach (var r in _messages) r.Highlight = false;
        _pinnedBottom = entry.PinnedBottom;
        _forceBottomUntil = DateTime.MinValue;
        _restoringUntil = DateTime.UtcNow.AddSeconds(2);
        if (entry.PinnedBottom) QueueScrollToBottom();
        else QueueScrollToOffset(entry.FromBottom);
        SetStatus($"back to {room.Name}");
    }

    // Restore a scroll position (distance from bottom) across
    // layout passes (rows/media settle after the room switch),
    // clamped to what exists now.
    private void QueueScrollToOffset(double fromBottom)
    {
        void Pass(int left) => DispatcherQueue.TryEnqueue(
            Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (DateTime.UtcNow > _restoringUntil) return;
            var sv = TimelineScroller();
            if (sv == null) return;
            HookScroller(sv);
            sv.UpdateLayout();
            sv.ChangeView(null, Math.Max(0,
                sv.ScrollableHeight - fromBottom), null, true);
            if (left > 0) Pass(left - 1);
        });
        Pass(3);
    }

    private void RoomSearch_TextChanged(object sender, TextChangedEventArgs e)
    {
        Refresh(_client.Rooms.Keys.ToList());
        _ = RunRoomSearchAsync(RoomSearch.Text);
    }

    // Eleflant parity: typing in the room-list box shows message
    // hits inline under the filtered rooms (local loaded hits at
    // once, then server hits merged), scoped to the selected
    // space; Enter still opens the full search panel. Clearing
    // the box hides the hits. Stale terms never overwrite newer.
    private async Task RunRoomSearchAsync(string raw)
    {
        int seq = ++_roomSearchSeq;
        _roomSearchCts?.Cancel();
        var cts = _roomSearchCts = new CancellationTokenSource();
        var term = raw.Trim();
        if (term.Length == 0)
        {
            RoomSearchHits.Children.Clear();
            RoomSearchHitsBar.Visibility = Visibility.Collapsed;
            return;
        }
        MatrixRoom? space = _selectedSpaceId != null
            && _client.Rooms.TryGetValue(_selectedSpaceId, out var sp)
            ? sp : null;
        var scopeIds = space == null ? null
            : DescendantIds(space)
                .Where(id => _client.Rooms.TryGetValue(id, out var r)
                    && !r.IsSpaceRoom)
                .ToHashSet();
        if (scopeIds is { Count: 0 }) scopeIds = null;
        var local = _client.LocalSearch(term, scopeIds);
        void Render(List<(MatrixRoom Room, MatrixEvent Event)> hits,
            string note)
        {
            RoomSearchHits.Children.Clear();
            RoomSearchHits.Children.Add(Text("Messages"));
            if (note.Length > 0)
                RoomSearchHits.Children.Add(Text(note));
            foreach (var h in hits.Take(50))
                RoomSearchHits.Children.Add(
                    SearchRow(h.Room, h.Event, term));
            RoomSearchHitsBar.Visibility = Visibility.Visible;
        }
        Render(local, "Searching…");
        await Task.Delay(350);
        if (seq != _roomSearchSeq) return;
        List<(MatrixRoom Room, MatrixEvent Event)> server;
        string? error = null;
        try { server = await _client.SearchAsync(term, scopeIds, cts.Token); }
        catch (OperationCanceledException) { return; }
        catch (Exception ex)
        {
            server = new();
            error = ex is TimeoutException
                ? "Server search timed out — loaded matches:"
                : "Server search failed — loaded matches:";
        }
        if (seq != _roomSearchSeq) return;
        var hits = MatrixClient.MergeSearchHits(server, local);
        Render(hits, error ?? (hits.Count == 0 ? "No message results."
            : server.Count == 0 && local.Count > 0
                ? "Matches from loaded messages:" : ""));
    }

    // File/audio tile tap: authenticated download (encrypted
    // attachments decrypted + hash-verified in DownloadAsync),
    // then open with the OS default app. Busy disables repeat
    // taps; failure stays on the status line and tap retries.
    private async void FileTile_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row
            || row.MediaMxc == null || row.FileBusy) return;
        row.FileBusy = true;
        SetStatus("downloading " + row.MediaName + "…");
        try
        {
            var file = await _client.DownloadAsync(
                row.MediaMxc, row.MediaName, row.FileJson);
            if (file == null)
            {
                SetStatus("download failed: " + row.MediaName
                    + " — tap to retry");
                return;
            }
            bool opened = false;
            try
            {
                opened = await Windows.System.Launcher
                    .LaunchUriAsync(new Uri(file));
            }
            catch { }
            if (!opened)
            {
                try
                {
                    System.Diagnostics.Process.Start(
                        new System.Diagnostics.ProcessStartInfo(file)
                        { UseShellExecute = true });
                    opened = true;
                }
                catch { }
            }
            SetStatus(opened ? "opened " + row.MediaName
                : "downloaded to " + file + " — no app opened it");
        }
        finally { row.FileBusy = false; }
    }

    // Enter in the room filter searches messages (scoped to the
    // selected space): typing "lamp" in a space only filtered
    // the room list and showed no message results.
    private void RoomSearch_KeyDown(object sender,
        Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Enter) return;
        e.Handled = true;
        OpenSearch(RoomSearch.Text.Trim());
    }

    private void Space_Click(object sender, RoutedEventArgs e) =>
        SelectSpace((sender as Button)?.Tag as string);

    // Drill into a subspace row: filter/title/rail highlight move
    // to the subspace, current space goes on the back trail.
    private void DrillSpace(string id) =>
        SelectSpace(id, new List<string?>(_spaceStack)
            { _selectedSpaceId });

    // Header back arrow: the space we drilled from, else the
    // hierarchy parent (rail pick), else Home.
    private void SpaceBack_Click(object sender, RoutedEventArgs e)
    {
        if (_spaceStack.Count > 0)
            SelectSpace(_spaceStack[^1],
                _spaceStack.Take(_spaceStack.Count - 1).ToList());
        else if (_selectedSpaceId != null)
            SelectSpace(ParentSpaceOf(_selectedSpaceId)?.Id);
    }

    private void SpaceHome_Click(object sender, RoutedEventArgs e) =>
        SelectSpace(null);

    // Home = all joined rooms. A space filters the room list to its
    // recursive descendants; hierarchy fetch so children outside
    // the sliding-sync window (and nested subspaces) still appear,
    // and ambiguous direct children get classified from their own
    // hierarchy/state (bounded cache in MatrixClient).
    // [stack] is the back-arrow trail; rail/Home picks pass none
    // and reset it.
    private async void SelectSpace(string? id,
        List<string?>? stack = null)
    {
        _selectedSpaceId = id;
        _spaceStack = stack ?? new List<string?>();
        _client.SubscribeSpace(id);
        if (RoomSearch.Text.Length > 0) RoomSearch.Text = "";
        _spacesSignature = "";
        Refresh(_client.Rooms.Keys.ToList());
        EnsureCurrentVisible();
        if (id == null)
        {
            // Home reset must not leave the previous space's
            // subtitle ("space: Juice · 3 rooms") up until the
            // next sync overwrites it.
            SetStatus($"signed in {_client.Session.UserId} · Home");
            return;
        }
        if (!_client.Rooms.TryGetValue(id, out var space)) return;
        SetStatus($"space: {space.Name}");
        try
        {
            await _client.LoadSpaceHierarchyAsync(space);
            if (_selectedSpaceId != id) return; // Home/other space won
            _spacesSignature = "";
            Refresh(_client.Rooms.Keys.ToList());
            EnsureCurrentVisible();
            int rooms = DescendantIds(space).Count(cid =>
                _client.Rooms.TryGetValue(cid, out var cr)
                && !cr.IsSpaceRoom);
            int subspaces = ChildSpacesOf(space).Count;
            SetStatus($"space: {space.Name} · "
                + (subspaces > 0
                    ? $"{subspaces} subspace{(subspaces == 1 ? "" : "s")} · "
                    : "")
                + $"{rooms} room{(rooms == 1 ? "" : "s")}");
        }
        catch (Exception ex)
        {
            if (_selectedSpaceId == id)
                SetStatus("space load failed: " + HumanError(ex));
        }
    }

    // Eleflant parity: picking a space/Home opens its first room
    // when the open room is not in it; empty space = no room open.
    private void EnsureCurrentVisible()
    {
        var visible = _rooms.Where(v => v.SectionHeader == null
            && !v.Room.IsSpaceRoom).ToList();
        if (_current != null && visible.Any(v => v.Room.Id == _current.Id))
            return;
        if (visible.Count > 0)
        {
            _suppressSelection = true;
            Rooms.SelectedItem = visible[0];
            _suppressSelection = false;
            SelectRoom(visible[0].Room, scrollBottom: true);
        }
        else if (_current != null)
        {
            _current = null;
            _client.Subscribe(null);
            _messages.Clear(); _rowByEvent.Clear();
            RoomTitle.Text = "Elephano";
            RoomTopic.Visibility = Visibility.Collapsed;
            HeaderInitial.Text = "?";
            HeaderAvatarBrush.ImageSource = null;
            _headerAvatarMxc = "";
            PinsButton.Content = "📌";
        }
    }

    // Call panel: read-only discovery/roster on open; the only
    // write in the whole feature is membership, from the
    // explicit Join listen button. No mic/camera/screen is
    // ever published (see Call.cs / docs/calls.md).
    private async void Call_Click(object sender, RoutedEventArgs e)
    {
        if (_callSession != null) { RenderCallPanel(); return; }
        RenderCallPanel();
        await RefreshCallAsync();
    }

    private async Task RefreshCallAsync()
    {
        if (_current == null || _callBusy) return;
        var room = _current;
        _callBusy = true;
        _callStatus = "Checking call state + transports (read-only)…";
        RenderCallPanel();
        try
        {
            await _client.FetchCallStateAsync(room);
            var (transports, notes) =
                await _client.DiscoverTransportsAsync();
            _callTransports = transports;
            _callNotes = notes;
            _callStatus = "";
        }
        catch (Exception ex)
        {
            _callStatus = "Call check failed: " + HumanError(ex);
        }
        finally
        {
            _callBusy = false;
            if (_panelKind == "call" && _callSession == null)
                RenderCallPanel();
        }
    }

    private void RenderCallPanel()
    {
        var body = new List<UIElement>();
        var room = _callSession != null
            ? _client.Rooms.GetValueOrDefault(_callSession.RoomId)
            : _current;
        if (room == null && _callSession == null)
        {
            body.Add(Text("Select a room first."));
            ShowPanel("Call", body, "call");
            return;
        }
        body.Add(Text(_callSession != null
            ? $"Listening in {_callSession.RoomName} "
                + $"({(_callSession.Sticky ? "sticky m.rtc.member" : "legacy call.member")}, "
                + "subscribe-only)"
            : $"Call in {room!.Name}"));
        if (room is { Encrypted: true } || room is { CallSlotEncryption: true })
            body.Add(Text("🔒 Encrypted room: call media is "
                + "end-to-end encrypted and Elephano has no E2EE "
                + "keys yet — joining may show black/silent tiles."));
        var members = room != null
            ? _client.ActiveCallMembers(room) : new List<CallMember>();
        body.Add(Text(members.Count == 0
            ? "Nobody is in the call right now."
            : $"In the call ({members.Count}):"));
        foreach (var m in members)
            body.Add(Text("• " + RoomVm.NameOf(room, m.UserId)
                + (m.DeviceId.Length > 0 ? $" ({m.DeviceId})" : "")
                + (m.Intent.Length > 0 ? $" · {m.Intent}" : "")
                + (m.Sticky ? " · sticky" : "")
                + (m.Transports.Count > 0
                    ? " · " + string.Join(", ",
                        m.Transports.Select(t => t.Describe()))
                    : "")));
        if (_callSession == null)
        {
            body.Add(Text(_callTransports.Count == 0
                ? "Discovered transports: none yet."
                : "Discovered transports: " + string.Join(", ",
                    _callTransports.Select(t => t.Describe()))));
            foreach (var note in _callNotes)
                body.Add(Text("· " + note));
            body.Add(Text("Join listen announces your membership "
                + "(others see you in the call) and subscribes to "
                + "audio/video/screenshare. Your microphone, "
                + "camera and screen are never published, and no "
                + "chat message is sent."));
            var join = new Button
            {
                Content = _callBusy ? "Working…" : "Join listen",
                IsEnabled = !_callBusy && room != null
                    && MatrixClient.SfuTargets(members,
                        _callTransports).Count > 0,
            };
            join.Click += async (_, _) => await JoinListenAsync();
            var refresh = new Button
            { Content = "Refresh", IsEnabled = !_callBusy };
            refresh.Click += async (_, _) =>
                await RefreshCallAsync();
            body.Add(join);
            body.Add(refresh);
        }
        else
        {
            foreach (var warning in _callSession.Warnings)
                body.Add(Text("⚠ " + warning));
            if (_callWebView != null) body.Add(_callWebView);
            var leave = new Button
            { Content = "Leave call", IsEnabled = !_callBusy };
            leave.Click += async (_, _) => await LeaveListenAsync();
            body.Add(leave);
        }
        _callStatusText = Text(_callStatus);
        body.Add(_callStatusText);
        ShowPanel("Call", body, "call");
    }

    private void SetCallStatus(string text)
    {
        _callStatus = text;
        if (_callStatusText != null) _callStatusText.Text = text;
    }

    private static string LivekitJs()
    {
        if (_livekitJs != null) return _livekitJs;
        using var stream = typeof(MainPage).Assembly
            .GetManifestResourceStream(
                "Elephano.livekit-client.umd.js")
            ?? throw new InvalidOperationException(
                "bundled livekit-client JS missing");
        using var reader = new System.IO.StreamReader(stream);
        return _livekitJs = reader.ReadToEnd();
    }

    private async Task JoinListenAsync()
    {
        if (_current == null || _callBusy || _callSession != null)
            return;
        var room = _current;
        _callBusy = true;
        _callStatus = "Joining listen-only…";
        RenderCallPanel();
        try
        {
            var session = await _client.JoinListenAsync(
                room, _callTransports);
            _callSession = session;
            _callPageReady = new TaskCompletionSource<bool>();
            var webView = new Microsoft.UI.Xaml.Controls.WebView2 { Height = 460 };
            _callWebView = webView;
            webView.WebMessageReceived += (_, args) =>
            {
                try
                {
                    var msg = System.Text.Json.JsonDocument.Parse(
                        args.WebMessageAsJson).RootElement;
                    // Android bridge stringifies twice.
                    if (msg.ValueKind
                        == System.Text.Json.JsonValueKind.String)
                        msg = System.Text.Json.JsonDocument.Parse(
                            msg.GetString()!).RootElement;
                    var kind = msg.TryGetProperty("kind", out var k)
                        ? k.GetString() : null;
                    DispatcherQueue.TryEnqueue(() =>
                    {
                        if (kind == "ready")
                            _callPageReady?.TrySetResult(true);
                        else if (kind == "status"
                            && msg.TryGetProperty("text", out var t))
                            SetCallStatus(t.GetString() ?? "");
                        else if (kind == "error"
                            && msg.TryGetProperty("text", out var et))
                            SetCallStatus("⚠ " + et.GetString());
                        else if (kind == "connected")
                            SetCallStatus("Listening "
                                + "(subscribe-only).");
                    });
                }
                catch { /* page messages are advisory */ }
            };
            RenderCallPanel();
            await webView.EnsureCoreWebView2Async();
            webView.NavigateToString(CallPage.Html(LivekitJs()));
            // Ready message, with a timeout fallback: the join
            // script is idempotent enough to run after load.
            await Task.WhenAny(_callPageReady.Task,
                Task.Delay(TimeSpan.FromSeconds(10)));
            var cfg = System.Text.Json.JsonSerializer.Serialize(
                new Dictionary<string, object?>
                {
                    ["connections"] = session.Connections.Select(c =>
                        new Dictionary<string, object?>
                        {
                            ["url"] = c.Url,
                            ["jwt"] = c.Jwt,
                            ["label"] = c.Label,
                        }).ToList(),
                    ["names"] = session.Names,
                });
            await webView.ExecuteScriptAsync(
                $"window.elephanoJoin({cfg})");
            SetCallStatus("Listening (subscribe-only) in "
                + session.RoomName + ".");
        }
        catch (Exception ex)
        {
            _callStatus = "Join listen failed: " + HumanError(ex);
            if (_callSession != null)
            {
                try { await _client.LeaveListenAsync(_callSession); }
                catch { }
                _callSession = null;
                _callWebView = null;
            }
        }
        finally
        {
            _callBusy = false;
            if (_panelKind == "call") RenderCallPanel();
        }
    }

    private async Task LeaveListenAsync()
    {
        if (_callSession == null || _callBusy) return;
        _callBusy = true;
        try
        {
            if (_callWebView != null)
                try
                {
                    await _callWebView.ExecuteScriptAsync(
                        "window.elephanoLeave()");
                }
                catch { }
            await _client.LeaveListenAsync(_callSession);
            _callStatus = "Left the call.";
        }
        catch (Exception ex)
        {
            _callStatus = "Leave failed (membership will "
                + "expire): " + HumanError(ex);
        }
        finally
        {
            _callSession = null;
            _callWebView = null;
            _callBusy = false;
            if (_panelKind == "call") RenderCallPanel();
        }
    }

    private void ShowPanel(string title, IEnumerable<UIElement> body,
        string kind = "")
    {
        // Preserve panel scroll across re-renders of the same
        // panel (inbox load more / auto-refresh, pins refresh).
        double offset = _panelKind == kind && kind.Length > 0
            ? PanelScroll.VerticalOffset : 0;
        _panelKind = kind;
        PanelTitle.Text = title;
        PanelBody.Children.Clear();
        foreach (var el in body) PanelBody.Children.Add(el);
        Panel.Visibility = Visibility.Visible;
        ApplyLayout();
        if (offset > 0) DispatcherQueue.TryEnqueue(
            Microsoft.UI.Dispatching.DispatcherQueuePriority.Low,
            () => PanelScroll.ChangeView(null, offset, null, true));
    }
    private void ClosePanel_Click(object sender, RoutedEventArgs e)
    {
        Panel.Visibility = Visibility.Collapsed;
        _panelKind = "";
        ApplyLayout();
    }

    private static TextBlock Text(string s) => new()
    {
        Text = s,
        Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 233, 237, 239)),
        TextWrapping = TextWrapping.Wrap
    };

    // Local fallback: mentions/replies in loaded timelines (these
    // are highlights by construction). Read state from the room's
    // read receipt when known, else from whether the room still
    // has unread notifications.
    private List<MatrixClient.Notification> LocalNotifications()
    {
        var me = _client.Session.UserId;
        var local = RoomVm.Short(me);
        var hits = new List<MatrixClient.Notification>();
        foreach (var r in _client.Rooms.Values)
        {
            int receiptAt = r.ReadReceiptEventId == null ? -1
                : r.Timeline.FindIndex(e => e.Id == r.ReadReceiptEventId);
            for (int i = 0; i < r.Timeline.Count; i++)
            {
                var ev = r.Timeline[i];
                if (ev.Type != "m.room.message" || ev.Sender == me) continue;
                if (!(ev.MentionsMe || ev.Body.Contains(me)
                    || ev.Body.Contains("@" + local)
                    || (ev.ReplyTo != null && r.Timeline.Any(
                        t => t.Id == ev.ReplyTo && t.Sender == me)))) continue;
                bool read = receiptAt >= 0 ? i <= receiptAt
                    : r.NotificationCount == 0;
                hits.Add(new MatrixClient.Notification(r, ev, read, ev.Ts,
                    Highlight: true));
            }
        }
        return hits;
    }

    // Merge deduped by room+canonical event (an edit is its
    // original: server + local scans surfaced both as duplicate
    // rows). Server entries win read/highlight flags; a newer
    // edit body still replaces the shown text, keeping the
    // original id so the row jumps to the message.
    private static void MergeInbox(InboxState state,
        IEnumerable<MatrixClient.Notification> items, bool server)
    {
        foreach (var item in items)
        {
            var key = MatrixClient.CanonicalEventId(item.Event);
            int at = state.Items.FindIndex(x => x.Room.Id == item.Room.Id
                && MatrixClient.CanonicalEventId(x.Event) == key);
            if (at < 0)
                state.Items.Add(item.Event.Edited
                    ? item with { Event = item.Event with { Id = key } }
                    : item);
            else if (server && !item.Event.Edited)
                state.Items[at] = item;
            else if (item.Event.Edited
                && item.Ts >= state.Items[at].Ts)
            {
                var existing = state.Items[at];
                state.Items[at] = existing with
                {
                    Event = item.Event with { Id = key },
                    Ts = item.Ts,
                    Read = server ? item.Read : existing.Read,
                    Highlight = existing.Highlight || item.Highlight,
                };
            }
        }
        state.Items.Sort((a, b) => b.Ts.CompareTo(a.Ts));
    }

    private void Inbox_Click(object sender, RoutedEventArgs e) =>
        _ = LoadInboxAsync(refresh: true);

    // refresh: first page again, merged over what is shown (older
    // pages and their token survive a refresh that adds nothing
    // new at the head only via merge; token resets to the fresh
    // first page's). Load more: next page via next_token. Either
    // failing keeps shown items, adds local fallback, and banners
    // the error; the token only advances on success, so Load more
    // retries the same page. All and Highlights keep separate
    // items/tokens, so switching modes never mixes pages.
    private async Task LoadInboxAsync(bool refresh)
    {
        var state = Inbox;
        if (_inboxLoading) return;
        if (!refresh && state.NextToken == null) return;
        _inboxLoading = true;
        int seq = ++_inboxSeq;
        RenderInbox();
        try
        {
            var page = await _client.NotificationsAsync(
                _inboxOnlyHighlight, refresh ? null : state.NextToken);
            if (seq != _inboxSeq) return;
            MergeInbox(state, page.Items, server: true);
            MergeInbox(state, LocalNotifications(), server: false);
            // Refresh after Load more must not lose the older-page
            // token: only adopt the fresh token when it pages past
            // everything already merged (first load / short list).
            if (!refresh || state.Items.Count <= page.Items.Count
                || state.NextToken == null)
                state.NextToken = page.NextToken;
            state.Loaded = true;
            _inboxError = null;
        }
        catch (Exception ex)
        {
            if (seq != _inboxSeq) return;
            MergeInbox(state, LocalNotifications(), server: false);
            _inboxError = "Couldn't load notifications from server: "
                + ex.Message + " — showing mentions from loaded rooms.";
        }
        finally
        {
            _inboxLoading = false;
            if (seq == _inboxSeq) RenderInbox();
        }
    }

    private Button Chip(string label, bool selected, Action onClick,
        bool enabled = true)
    {
        var b = new Button
        {
            Content = label,
            IsEnabled = enabled && !_inboxLoading,
            Background = new SolidColorBrush(selected
                ? Windows.UI.Color.FromArgb(255, 0xC9, 0xA7, 0xEB)
                : Windows.UI.Color.FromArgb(255, 0x2A, 0x21, 0x35)),
            Foreground = new SolidColorBrush(selected
                ? Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30)
                : Windows.UI.Color.FromArgb(255, 0xED, 0xE7, 0xF6)),
            FontWeight = selected
                ? Microsoft.UI.Text.FontWeights.Bold
                : Microsoft.UI.Text.FontWeights.Normal,
        };
        b.Click += (_, _) => onClick();
        return b;
    }

    private void SetInboxMode(bool onlyHighlight)
    {
        if (_inboxOnlyHighlight == onlyHighlight) { RenderInbox(); return; }
        _inboxOnlyHighlight = onlyHighlight;
        _inboxError = null;
        // Cached mode: show instantly, no refetch. First visit loads.
        if (Inbox.Loaded) RenderInbox();
        else _ = LoadInboxAsync(refresh: true);
    }

    private void RenderInbox(string? banner = null)
    {
        var state = Inbox;
        var body = new List<UIElement>();
        // Cinny-style filters: All / Highlights, plus this-room only.
        // Chips wrap onto two rows: All/Highlights, then the
        // this-room filter (long room names overflowed one row).
        var chips = new StackPanel { Spacing = 8 };
        var chipRow = new StackPanel
        { Orientation = Orientation.Horizontal, Spacing = 8 };
        chipRow.Children.Add(Chip("All", !_inboxOnlyHighlight,
            () => SetInboxMode(false)));
        chipRow.Children.Add(Chip("Highlights", _inboxOnlyHighlight,
            () => SetInboxMode(true)));
        chips.Children.Add(chipRow);
        chips.Children.Add(Chip(
            _current == null ? "This room" : $"This room: {_current.Name}",
            _inboxCurrentRoomOnly,
            () => { _inboxCurrentRoomOnly = !_inboxCurrentRoomOnly;
                    RenderInbox(); },
            enabled: _current != null));
        body.Add(chips);
        var error = banner ?? _inboxError;
        if (error != null)
            body.Add(new Border
            {
                Background = new SolidColorBrush(
                    Windows.UI.Color.FromArgb(255, 0x5C, 0x2E, 0x2E)),
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(10, 8, 10, 8),
                Child = Text(error),
            });
        var shown = _inboxCurrentRoomOnly && _current != null
            ? state.Items.Where(n => n.Room.Id == _current.Id).ToList()
            : state.Items;
        int unread = shown.Count(n => !n.Read);
        var header = new StackPanel
        { Orientation = Orientation.Horizontal, Spacing = 8 };
        header.Children.Add(Text(shown.Count == 0
            ? (_inboxLoading ? "Loading notifications…"
                : _inboxCurrentRoomOnly && _current != null
                    ? $"No notifications in {_current.Name} yet."
                    : _inboxOnlyHighlight ? "No mentions."
                    : "No notifications.")
            : $"{unread} unread · {shown.Count} shown"));
        var refresh = new Button
        {
            Content = _inboxLoading ? "Loading…" : "↻ Refresh",
            IsEnabled = !_inboxLoading,
        };
        ToolTipService.SetToolTip(refresh, "Refresh notifications");
        refresh.Click += (_, _) => _ = LoadInboxAsync(refresh: true);
        header.Children.Add(refresh);
        body.Add(header);
        DateTime prevDay = DateTime.MinValue;
        foreach (var n in shown)
        {
            var day = DateTimeOffset.FromUnixTimeMilliseconds(n.Ts)
                .LocalDateTime.Date;
            if (day != prevDay)
            {
                prevDay = day;
                body.Add(new TextBlock
                {
                    Text = day == DateTime.Today ? "Today"
                        : day == DateTime.Today.AddDays(-1) ? "Yesterday"
                        : day.ToString("dddd, MMMM d"),
                    FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                    Foreground = new SolidColorBrush(
                        Windows.UI.Color.FromArgb(255, 0x9C, 0x8B, 0xB5)),
                    Margin = new Thickness(2, 8, 0, 0),
                });
            }
            body.Add(InboxRow(n));
        }
        if (state.NextToken != null)
        {
            var more = new Button
            {
                Content = _inboxLoading ? "Loading…"
                    : _inboxCurrentRoomOnly
                        ? "Load more (searches older notifications)"
                        : "Load more",
                IsEnabled = !_inboxLoading,
                HorizontalAlignment = HorizontalAlignment.Stretch,
            };
            more.Click += (_, _) => _ = LoadInboxAsync(refresh: false);
            body.Add(more);
        }
        else if (state.Items.Count > 0 && !_inboxLoading)
            body.Add(Text("End of notifications."));
        ShowPanel("Inbox", body, "inbox");
    }

    // Structured row like Eleflant/Cinny: room avatar, title
    // (mentioned-you for highlights), sender:body, stamp, unread
    // dot + tint; read rows dimmed.
    private Button InboxRow(MatrixClient.Notification n)
    {
        var when = DateTimeOffset.FromUnixTimeMilliseconds(n.Ts)
            .LocalDateTime.ToString("MMM d HH:mm");
        var text = RoomVm.PreviewText(n.Event);
        bool repliedToYou = n.Event.ReplyTo != null
            && n.Room.Timeline.Any(t => t.Id == n.Event.ReplyTo
                && t.Sender == _client.Session.UserId);
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = new GridLength(44) });
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = GridLength.Auto });
        var avatar = new Grid { Width = 36, Height = 36 };
        avatar.Children.Add(new Border
        {
            CornerRadius = new CornerRadius(18),
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x6D, 0x4C, 0x9F)),
            Child = new TextBlock
            {
                Text = InitialOf(n.Room.Name),
                Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
                FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        });
        var inboxBrush = new ImageBrush { Stretch = Stretch.UniformToFill };
        avatar.Children.Add(new Ellipse
            { Width = 36, Height = 36, Fill = inboxBrush });
        if (n.Room.AvatarMxc.Length > 0)
            _ = LoadAvatarBrushAsync(n.Room.AvatarMxc, inboxBrush);
        grid.Children.Add(avatar);
        var lines = new StackPanel { Spacing = 2 };
        lines.Children.Add(new TextBlock
        {
            Text = repliedToYou ? $"{n.Room.Name} — replied to you"
                : n.Highlight ? $"{n.Room.Name} — mentioned you"
                : n.Room.Name,
            FontWeight = n.Read ? Microsoft.UI.Text.FontWeights.Normal
                : Microsoft.UI.Text.FontWeights.Bold,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        lines.Children.Add(new TextBlock
        {
            Text = $"{RoomVm.NameOf(n.Room, n.Event.Sender)}: {text}",
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0xB9, 0xA8, 0xCC)),
            FontSize = 13, MaxLines = 2,
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.Wrap,
        });
        Grid.SetColumn(lines, 1);
        grid.Children.Add(lines);
        var right = new StackPanel
        { Orientation = Orientation.Horizontal, Spacing = 6 };
        right.Children.Add(new TextBlock
        {
            Text = when, FontSize = 11,
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x9C, 0x8B, 0xB5)),
        });
        if (!n.Read)
            right.Children.Add(new Ellipse
            {
                Width = 10, Height = 10,
                Fill = new SolidColorBrush(
                    Windows.UI.Color.FromArgb(255, 0xE5, 0x48, 0x4D)),
                VerticalAlignment = VerticalAlignment.Center,
            });
        Grid.SetColumn(right, 2);
        grid.Children.Add(right);
        var btn = new Button
        {
            Content = grid,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new Thickness(10, 8, 10, 8),
            CornerRadius = new CornerRadius(10),
            Background = new SolidColorBrush(n.Read
                ? Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30)
                : Windows.UI.Color.FromArgb(255, 0x3D, 0x2C, 0x55)),
            Opacity = n.Read ? 0.7 : 1.0,
        };
        var room = n.Room; var ev = n.Event;
        btn.Click += (_, _) => JumpToEvent(room, ev,
            msg => RenderInbox(msg + " — pick another, or Refresh."));
        return btn;
    }

    // ---- Pinned messages (read-only; sending disabled) ----
    private static string PinsSignature(MatrixRoom room) =>
        room.Id + "|" + string.Join(",", room.PinnedEventIds);

    private void Pins_Click(object sender, RoutedEventArgs e)
    {
        if (_current == null)
        {
            ShowPanel("Pinned messages", new UIElement[]
                { Text("Select a room to see its pinned messages.") },
                "pins");
            return;
        }
        _ = LoadPinsAsync();
    }

    // Fetch every pinned event (timeline first, then /event for
    // pins outside loaded history), newest pin first. Shown pins
    // survive a failed refresh behind an error banner, like the
    // inbox. No pin/unpin actions: sending stays disabled.
    private async Task LoadPinsAsync()
    {
        var room = _current;
        if (room == null || _pinsLoading) return;
        _pinsLoading = true;
        int seq = ++_pinsSeq;
        if (_pinsRoomId != room.Id) _pinItems.Clear();
        _pinsRoomId = room.Id;
        _pinsSignature = PinsSignature(room);
        RenderPins();
        try
        {
            var ids = room.PinnedEventIds.AsEnumerable().Reverse().ToList();
            using var gate = new SemaphoreSlim(6);
            var fetched = await Task.WhenAll(ids.Select(async id =>
            {
                var key = room.Id + "\n" + id;
                if (_pinEventCache.TryGetValue(key, out var cached))
                    return (Id: id, Event: (MatrixEvent?)cached);
                await gate.WaitAsync();
                try
                {
                    var ev = await _client.GetEventAsync(room, id);
                    if (ev != null) _pinEventCache[key] = ev;
                    return (Id: id, Event: ev);
                }
                finally { gate.Release(); }
            }));
            // Sender avatars for pins by people outside the lazy
            // member set; profile lookup, negative-cached.
            await Task.WhenAll(fetched
                .Where(f => f.Event != null)
                .Select(f => f.Event!.Sender).Distinct()
                .Where(s => !_client.UserAvatars.ContainsKey(s))
                .Select(s => _client.GetUserAvatarAsync(s)));
            if (seq != _pinsSeq) return;
            _pinItems = fetched.ToList();
            _pinsError = null;
        }
        catch (Exception ex)
        {
            if (seq != _pinsSeq) return;
            _pinsError = "Couldn't load pinned messages: " + ex.Message
                + (_pinItems.Count > 0 ? " — showing pins already loaded." : "");
        }
        finally
        {
            _pinsLoading = false;
            if (seq == _pinsSeq && _panelKind == "pins") RenderPins();
            // Pins changed again mid-load: reload once, current.
            if (_panelKind == "pins" && _current != null
                && _pinsSignature != PinsSignature(_current))
                _ = LoadPinsAsync();
        }
    }

    private void RenderPins(string? banner = null)
    {
        var room = _pinsRoomId != null
            && _client.Rooms.TryGetValue(_pinsRoomId, out var r) ? r : _current;
        var body = new List<UIElement>();
        int count = room?.PinnedEventIds.Count ?? 0;
        // Vertical: subtitle + Refresh side by side overflowed
        // the 340px panel and clipped the button (PC screenshot).
        var header = new StackPanel { Spacing = 6 };
        header.Children.Add(Text(room == null
            ? "Select a room to see its pinned messages."
            : count == 0 ? $"No pinned messages in {room.Name}."
            : $"{count} pinned in {room.Name} · newest pin first"));
        var refresh = new Button
        {
            Content = _pinsLoading ? "Loading…" : "↻ Refresh",
            IsEnabled = !_pinsLoading && room != null,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        ToolTipService.SetToolTip(refresh, "Refresh pinned messages");
        refresh.Click += (_, _) => _ = LoadPinsAsync();
        header.Children.Add(refresh);
        body.Add(header);
        var error = banner ?? _pinsError;
        if (error != null)
            body.Add(new Border
            {
                Background = new SolidColorBrush(
                    Windows.UI.Color.FromArgb(255, 0x5C, 0x2E, 0x2E)),
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(10, 8, 10, 8),
                Child = Text(error),
            });
        if (room != null)
            foreach (var item in _pinItems) body.Add(PinRow(room, item));
        if (_pinsLoading && _pinItems.Count == 0 && count > 0)
            body.Add(Text("Loading pinned messages…"));
        body.Add(new TextBlock
        {
            Text = "Read-only: pinning and unpinning are disabled "
                + "while sending is disabled. Click a pin to jump to it.",
            FontSize = 12, TextWrapping = TextWrapping.Wrap,
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x9C, 0x8B, 0xB5)),
        });
        ShowPanel("📌 Pinned messages", body, "pins");
    }

    // Structured row like the inbox: circular center-crop sender
    // avatar (square crop thumbnail only, initial fallback — never
    // stretched), sender, body, stamp. Click jumps + highlights,
    // fetching context when the pin is outside loaded history;
    // failure reopens this panel with the reason.
    private Button PinRow(MatrixRoom room, (string Id, MatrixEvent? Event) item)
    {
        var ev = item.Event;
        var sender = ev == null ? "Unavailable" : RoomVm.NameOf(room, ev.Sender);
        var text = ev == null
            ? "Message deleted or not loadable from server"
            : ev.Type == "m.room.encrypted" ? "🔒 " + (ev.DecryptError ?? "Encrypted message")
            : ev.MsgType == "m.image" && RoomVm.IsFilename(ev.Body)
                ? "🖼 " + ev.Body
            : ev.MsgType == "m.video" ? "🎬 " + ev.Body
            : ev.MsgType == "m.file" ? "📎 " + ev.Body
            : ev.Body;
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = new GridLength(44) });
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = GridLength.Auto });
        var avatar = new Grid { Width = 36, Height = 36 };
        avatar.Children.Add(new Border
        {
            CornerRadius = new CornerRadius(18),
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x6D, 0x4C, 0x9F)),
            Child = new TextBlock
            {
                Text = InitialOf(sender),
                Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
                FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        });
        var pinBrush = new ImageBrush { Stretch = Stretch.UniformToFill };
        avatar.Children.Add(new Ellipse
            { Width = 36, Height = 36, Fill = pinBrush });
        if (ev != null
            && _client.UserAvatars.TryGetValue(ev.Sender, out var mxc)
            && mxc.Length > 0)
            _ = LoadAvatarBrushAsync(mxc, pinBrush);
        grid.Children.Add(avatar);
        var lines = new StackPanel { Spacing = 2 };
        lines.Children.Add(new TextBlock
        {
            Text = "📌 " + sender,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        lines.Children.Add(new TextBlock
        {
            Text = text,
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0xB9, 0xA8, 0xCC)),
            FontSize = 13, MaxLines = 3,
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.Wrap,
        });
        Grid.SetColumn(lines, 1);
        grid.Children.Add(lines);
        if (ev != null && ev.Ts > 0)
        {
            var stamp = new TextBlock
            {
                Text = DateTimeOffset.FromUnixTimeMilliseconds(ev.Ts)
                    .LocalDateTime.ToString("MMM d HH:mm"),
                FontSize = 11,
                Foreground = new SolidColorBrush(
                    Windows.UI.Color.FromArgb(255, 0x9C, 0x8B, 0xB5)),
            };
            Grid.SetColumn(stamp, 2);
            grid.Children.Add(stamp);
        }
        var btn = new Button
        {
            Content = grid,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new Thickness(10, 8, 10, 8),
            CornerRadius = new CornerRadius(10),
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30)),
            Opacity = ev == null ? 0.7 : 1.0,
        };
        ToolTipService.SetToolTip(btn, "Jump to this pinned message");
        var target = ev ?? new MatrixEvent(item.Id, "", "m.room.message",
            "", null, 0, null, null, null);
        btn.Click += (_, _) => JumpToEvent(room, target,
            msg => RenderPins(msg + " — pick another pin, or Refresh."));
        return btn;
    }

    // Search panel: server search with loaded-messages fallback.
    // Rows carry room avatar, sender display name, date/time and
    // a snippet around the match; errors stay visible above any
    // fallback hits instead of looking like "no results".
    private void Search_Click(object sender, RoutedEventArgs e) =>
        OpenSearch("");

    private void OpenSearch(string initialTerm)
    {
        // Scope: selected space's descendant rooms, else all.
        MatrixRoom? space = _selectedSpaceId != null
            && _client.Rooms.TryGetValue(_selectedSpaceId, out var sp)
            ? sp : null;
        var scopeIds = space == null ? null
            : DescendantIds(space)
                .Where(id => _client.Rooms.TryGetValue(id, out var r)
                    && !r.IsSpaceRoom)
                .ToHashSet();
        if (scopeIds is { Count: 0 }) { scopeIds = null; space = null; }
        var box = new TextBox
        {
            PlaceholderText = space == null ? "Search messages"
                : $"Search messages in {space.Name}",
            Text = initialTerm,
        };
        var results = new StackPanel { Spacing = 6 };
        CancellationTokenSource? searchCts = null;
        // Explicit trigger, called on open (initial term) and on
        // every TextChanged. The old open path relied on a
        // programmatic Text nudge raising TextChanged; when it
        // did not, Home search sat blank with no "Searching…"
        // until the term was retyped. The synchronous head of
        // this method renders the indicator + local loaded hits
        // before any await, so neither open nor typing can show
        // a blank panel; the server leg is debounced, cancels
        // the previous term's request, and is bounded by
        // MatrixClient.SearchTimeout.
        async Task RunSearch(string raw)
        {
            int seq = ++_searchSeq;
            searchCts?.Cancel();
            var cts = searchCts = new CancellationTokenSource();
            var term = raw.Trim();
            results.Children.Clear();
            if (term.Length == 0) return;
            var local = _client.LocalSearch(term, scopeIds);
            results.Children.Add(Text("Searching…"));
            foreach (var h in local)
                results.Children.Add(SearchRow(h.Room, h.Event, term));
            await Task.Delay(350);
            if (seq != _searchSeq) return;
            List<(MatrixRoom Room, MatrixEvent Event)> server;
            string? error = null;
            try
            {
                server = await _client.SearchAsync(
                    term, scopeIds, cts.Token);
            }
            catch (OperationCanceledException)
            {
                return; // superseded by a newer term
            }
            catch (Exception ex)
            {
                server = new();
                error = ex is TimeoutException
                    ? "Server search timed out after "
                        + $"{MatrixClient.SearchTimeout.TotalSeconds:0}s"
                    : "Server search failed: " + HumanError(ex);
            }
            if (seq != _searchSeq) return;
            var hits = MatrixClient.MergeSearchHits(server, local);
            bool fallback = server.Count == 0 && local.Count > 0;
            results.Children.Clear();
            if (error != null)
                results.Children.Add(new Border
                {
                    Background = new SolidColorBrush(
                        Windows.UI.Color.FromArgb(255, 0x5C, 0x2E, 0x2E)),
                    CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(10, 8, 10, 8),
                    Child = Text(error + (fallback
                        ? " — showing matches from loaded messages."
                        : "")),
                });
            else if (fallback)
                results.Children.Add(Text(
                    "No server results — matches from loaded messages:"));
            if (hits.Count == 0 && error == null)
                results.Children.Add(Text("No results."));
            foreach (var h in hits)
                results.Children.Add(SearchRow(h.Room, h.Event, term));
        }
        box.TextChanged += (_, _) => _ = RunSearch(box.Text);
        ShowPanel(space == null ? "Search" : $"Search in {space.Name}",
            new UIElement[] { box, results }, "search");
        // Open trigger: searching indicator + local hits render
        // synchronously inside RunSearch, before focus settles.
        if (initialTerm.Trim().Length > 0)
            _ = RunSearch(initialTerm);
        DispatcherQueue.TryEnqueue(() =>
        {
            box.Focus(FocusState.Programmatic);
            box.SelectionStart = box.Text.Length;
        });
    }

    private Button SearchRow(MatrixRoom room, MatrixEvent ev, string term)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = new GridLength(44) });
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = GridLength.Auto });
        var avatar = new Grid { Width = 36, Height = 36 };
        avatar.Children.Add(new Border
        {
            CornerRadius = new CornerRadius(18),
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x6D, 0x4C, 0x9F)),
            Child = new TextBlock
            {
                Text = InitialOf(room.Name),
                Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
                FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        });
        var brush = new ImageBrush { Stretch = Stretch.UniformToFill };
        avatar.Children.Add(new Ellipse
            { Width = 36, Height = 36, Fill = brush });
        if (room.AvatarMxc.Length > 0)
            _ = LoadAvatarBrushAsync(room.AvatarMxc, brush);
        grid.Children.Add(avatar);
        // Snippet centered on the match, not the whole message.
        var body = RoomVm.PreviewText(ev);
        int at = body.IndexOf(term, StringComparison.OrdinalIgnoreCase);
        var snippet = at < 0 ? body
            : (at > 40 ? "…" : "")
              + body.Substring(Math.Max(0, at - 40),
                  Math.Min(body.Length - Math.Max(0, at - 40), 140))
              + (at + 100 < body.Length ? "…" : "");
        var lines = new StackPanel { Spacing = 2 };
        lines.Children.Add(new TextBlock
        {
            Text = $"{room.Name} — {RoomVm.NameOf(room, ev.Sender)}",
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        lines.Children.Add(new TextBlock
        {
            Text = snippet,
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0xB9, 0xA8, 0xCC)),
            FontSize = 13, MaxLines = 2,
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.Wrap,
        });
        Grid.SetColumn(lines, 1);
        grid.Children.Add(lines);
        var stampDay = ev.Ts == 0 ? "" : RoomVm.Stamp(ev.Ts);
        var stamp = new TextBlock
        {
            Text = ev.Ts == 0 ? ""
                : stampDay.Contains(':') ? stampDay
                : stampDay + "\n"
                  + DateTimeOffset.FromUnixTimeMilliseconds(ev.Ts)
                      .LocalDateTime.ToString("HH:mm"),
            FontSize = 11, TextAlignment = TextAlignment.Right,
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x9C, 0x8B, 0xB5)),
        };
        Grid.SetColumn(stamp, 2);
        grid.Children.Add(stamp);
        var btn = new Button
        {
            Content = grid,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new Thickness(10, 8, 10, 8),
            CornerRadius = new CornerRadius(10),
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30)),
        };
        btn.Click += (_, _) => JumpToEvent(room, ev,
            msg => SetStatus(msg));
        return btn;
    }

    private void Settings_Click(object sender, RoutedEventArgs e)
    {
        var logout = new Button { Content = "Log out" };
        logout.Click += async (_, _) =>
        {
            _syncCts?.Cancel();
            if (_callSession != null)
            {
                try { await _client.LeaveListenAsync(_callSession); }
                catch { }
                _callSession = null; _callWebView = null;
            }
            await _client.LogoutAsync();
            // Clear every stale surface: header, rail, room list,
            // search, status, panels — nothing from the old
            // account may show behind the login overlay.
            _current = null; _messages.Clear(); _rowByEvent.Clear();
            _rooms.Clear(); _roomVmById.Clear(); _headerVms.Clear();
            _spacesSignature = "";
            _inboxStates.Clear(); _inboxError = null;
            _backStack.Clear(); UpdateBackButton();
            _pinItems.Clear(); _pinEventCache.Clear();
            _pinsRoomId = null; _pinsSignature = ""; _pinsError = null;
            _pinsSeq++; PinsButton.Content = "📌";
            _inboxOnlyHighlight = false; _inboxCurrentRoomOnly = false;
            _inboxSeq++; _searchSeq++;
            _selectedSpaceId = null; _spaceStack.Clear();
            _spaceAvatars.Clear(); _spaceHeaderMxc = "\0";
            _headerAvatarMxc = "";
            _syncError = "";
            SyncErrorBar.Visibility = Visibility.Collapsed;
            LoadOlderBar.Visibility = Visibility.Collapsed;
            JumpUnread.Visibility = Visibility.Collapsed;
            JumpBottom.Visibility = Visibility.Collapsed;
            RoomTitle.Text = "Elephano";
            RoomTopic.Text = "";
            RoomTopic.Visibility = Visibility.Collapsed;
            PresenceText.Text = "";
            PresenceText.Visibility = Visibility.Collapsed;
            HeaderInitial.Text = "?";
            HeaderAvatarBrush.ImageSource = null;
            HomeTitle.Text = "Home";
            SpaceTopic.Text = "";
            SpaceTopic.Visibility = Visibility.Collapsed;
            SpaceHeaderAvatar.Visibility = Visibility.Collapsed;
            SpaceBackButton.Visibility = Visibility.Collapsed;
            SpaceHomeButton.Visibility = Visibility.Collapsed;
            if (RoomSearch.Text.Length > 0) RoomSearch.Text = "";
            // Search-clear refresh may have rebuilt the rail.
            SpacesRail.Children.Clear();
            _spacesSignature = "";
            RoomsEmpty.Text = "No rooms yet — syncing…";
            RoomsEmpty.Visibility = Visibility.Visible;
            SetStatus("", transient: false);
            _showRooms = true;
            Panel.Visibility = Visibility.Collapsed;
            _panelKind = "";
            ApplyLayout();
            LoginStatus.Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0xF1, 0xEA, 0xF9));
            LoginStatus.Text = "Logged out.";
            LoginOverlay.Visibility = Visibility.Visible;
        };
        UIElement Row(string icon, string title, string sub) => new Border
        {
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30)),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 10, 12, 10),
            Child = new StackPanel { Spacing = 2, Children =
            {
                Text($"{icon}  {title}"),
                new TextBlock
                {
                    Text = sub, FontSize = 12, TextWrapping = TextWrapping.Wrap,
                    Foreground = new SolidColorBrush(
                        Windows.UI.Color.FromArgb(255, 0xB9, 0xA8, 0xCC)),
                },
            } },
        };
        // Own profile: avatar image + display name (profile
        // lookup fills UserAvatars/UserNames when not in member
        // state yet), MXID + homeserver under it.
        var me = _client.Session.UserId;
        var profileGrid = new Grid();
        profileGrid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = new GridLength(56) });
        profileGrid.ColumnDefinitions.Add(new ColumnDefinition
            { Width = new GridLength(1, GridUnitType.Star) });
        var myAvatar = new Grid { Width = 48, Height = 48 };
        myAvatar.Children.Add(new Border
        {
            CornerRadius = new CornerRadius(24),
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x6D, 0x4C, 0x9F)),
            Child = new TextBlock
            {
                Text = InitialOf(RoomVm.Short(me)),
                Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
                FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                FontSize = 18,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        });
        var myBrush = new ImageBrush { Stretch = Stretch.UniformToFill };
        myAvatar.Children.Add(new Ellipse
            { Width = 48, Height = 48, Fill = myBrush });
        profileGrid.Children.Add(myAvatar);
        var myName = new TextBlock
        {
            Text = _client.UserNames.GetValueOrDefault(me,
                RoomVm.Short(me)),
            FontSize = 17,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
            TextTrimming = TextTrimming.CharacterEllipsis,
        };
        var myLines = new StackPanel { Spacing = 2 };
        myLines.Children.Add(myName);
        myLines.Children.Add(new TextBlock
        {
            Text = me + "\n" + _client.Session.Homeserver,
            FontSize = 12, TextWrapping = TextWrapping.Wrap,
            Foreground = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0xB9, 0xA8, 0xCC)),
        });
        Grid.SetColumn(myLines, 1);
        profileGrid.Children.Add(myLines);
        var profile = new Border
        {
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30)),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 10, 12, 10),
            Child = profileGrid,
        };
        _ = _client.GetUserAvatarAsync(me).ContinueWith(t =>
        {
            if (t.Status != TaskStatus.RanToCompletion) return;
            DispatcherQueue.TryEnqueue(() =>
            {
                if (t.Result.Length > 0)
                    _ = LoadAvatarBrushAsync(t.Result, myBrush);
                if (_client.UserNames.TryGetValue(me, out var display))
                    myName.Text = display;
            });
        }, TaskScheduler.Default);
        var settingsBody = new List<UIElement>
        {
            profile,
            Row("☁", "Sliding sync", "MSC4186 (simplified)"),
            Row("🔒", "Sending", "Chat sending disabled; call membership only from Join listen"),
        };
        settingsBody.AddRange(E2eeSettingsElements());
        settingsBody.Add(logout);
        ShowPanel("Settings", settingsBody, "settings");
    }
}
