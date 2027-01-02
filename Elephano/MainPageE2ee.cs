using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Elephano;

// Settings E2EE section + SAS verification panel + request-keys
// row action. All crypto work lives in E2ee; this is rendering
// and button wiring only. Status/progress text never contains
// key material or message plaintext.
public sealed partial class MainPage
{
    private TextBlock? _e2eeStatusText;
    private bool _e2eeBusy;

    private string E2eeStatusLine()
    {
        var crypto = _client.Crypto;
        var line = crypto.Status;
        if (crypto.LastError.Length > 0)
            line += "\n⚠ " + crypto.LastError;
        return line;
    }

    private Border E2eeCard(params UIElement[] children)
    {
        var stack = new StackPanel { Spacing = 6 };
        foreach (var child in children) stack.Children.Add(child);
        return new Border
        {
            Background = new SolidColorBrush(
                Windows.UI.Color.FromArgb(255, 0x24, 0x1B, 0x30)),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 10, 12, 10),
            Child = stack,
        };
    }

    private TextBlock E2eeSub(string text) => new()
    {
        Text = text,
        FontSize = 12,
        TextWrapping = TextWrapping.Wrap,
        Foreground = new SolidColorBrush(
            Windows.UI.Color.FromArgb(255, 0xB9, 0xA8, 0xCC)),
    };

    private Button E2eeButton(string label, Func<Task> action)
    {
        var button = new Button
        {
            Content = label,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            IsEnabled = !_e2eeBusy,
        };
        button.Click += async (_, _) =>
        {
            if (_e2eeBusy) return;
            _e2eeBusy = true;
            button.IsEnabled = false;
            try { await action(); }
            catch (Exception ex)
            {
                if (_e2eeStatusText != null)
                    _e2eeStatusText.Text = "⚠ " + ex.Message;
                SetStatus("⚠ " + ex.Message);
            }
            finally
            {
                _e2eeBusy = false;
                button.IsEnabled = true;
                if (_e2eeStatusText != null)
                    _e2eeStatusText.Text = E2eeStatusLine();
                Refresh(_client.Rooms.Keys.ToList());
            }
        };
        return button;
    }

    private IEnumerable<UIElement> E2eeSettingsElements()
    {
        var crypto = _client.Crypto;
        _e2eeStatusText = E2eeSub(E2eeStatusLine());
        var elements = new List<UIElement>();
        if (!CryptoNative.Available)
        {
            elements.Add(E2eeCard(
                Text("🔐 End-to-end encryption"),
                E2eeSub("Crypto library (elephano_crypto, vodozemac) "
                    + "is missing from this build. Encrypted rooms "
                    + "cannot be decrypted; unencrypted rooms work."),
                _e2eeStatusText));
            return elements;
        }
        crypto.Init();
        var backupText = E2eeSub("key backup: checking…");
        _ = crypto.GetBackupInfoAsync().ContinueWith(t =>
        {
            if (t.Status == TaskStatus.RanToCompletion)
                DispatcherQueue.TryEnqueue(() =>
                    backupText.Text = "key backup: " + t.Result.Summary);
        }, TaskScheduler.Default);

        var recoveryBox = new TextBox
        {
            PlaceholderText = "Recovery key (XXXX XXXX …)",
            AcceptsReturn = false,
        };
        var passphraseBox = new PasswordBox
        {
            PlaceholderText = "…or SSSS passphrase",
        };
        var progress = E2eeSub("");
        void Progress(string message) => DispatcherQueue.TryEnqueue(
            () => progress.Text = message);

        var devicesStack = new StackPanel { Spacing = 4 };
        var loadDevices = E2eeButton("Show my devices / verify", async () =>
        {
            var devices = await crypto.QueryDevicesAsync(
                _client.Session.UserId);
            devicesStack.Children.Clear();
            foreach (var device in devices)
            {
                var label = device.DeviceId
                    + (device.DeviceId == _client.Session.DeviceId
                        ? " (this device)" : "")
                    + (device.CrossSigned ? " · cross-signed ✓" : "")
                    + (!device.SelfSigned ? " · ⚠ bad self-signature" : "");
                devicesStack.Children.Add(E2eeSub(label));
                if (device.DeviceId != _client.Session.DeviceId)
                {
                    var captured = device;
                    devicesStack.Children.Add(E2eeButton(
                        $"Verify {device.DeviceId} (SAS emoji)",
                        () => crypto.StartVerificationAsync(
                            captured.UserId, captured.DeviceId)));
                }
            }
            if (devices.Count == 0)
                devicesStack.Children.Add(
                    E2eeSub("no devices with published keys"));
        });

        elements.Add(E2eeCard(
            Text("🔐 End-to-end encryption"),
            E2eeSub($"device {_client.Session.DeviceId} · "
                + $"{crypto.MegolmSessionCount} megolm sessions · "
                + $"vodozemac {CryptoNative.Version}"),
            E2eeSub("session key (fingerprint):\n" + crypto.Fingerprint),
            E2eeSub("store protection: " + crypto.StoreProtection),
            backupText,
            _e2eeStatusText,
            recoveryBox,
            E2eeButton("Restore with recovery key", async () =>
            {
                await crypto.RestoreWithRecoveryKeyAsync(
                    recoveryBox.Text, Progress);
                recoveryBox.Text = "";
            }),
            passphraseBox,
            E2eeButton("Restore with passphrase", async () =>
            {
                await crypto.RestoreWithPassphraseAsync(
                    passphraseBox.Password, Progress);
                passphraseBox.Password = "";
            }),
            progress,
            E2eeButton("Request secrets from my other devices",
                () => crypto.RequestSecretsAsync()),
            E2eeButton("Restore key backup now",
                () => crypto.RestoreBackupAsync(Progress)),
            E2eeButton("Cross-sign this device",
                () => crypto.SignOwnDeviceAsync()),
            E2eeButton("Re-upload device/one-time keys",
                () => crypto.EnsureKeysUploadedAsync()),
            loadDevices,
            devicesStack));
        return elements;
    }

    private async void RequestKeys_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is not Row row
            || row.EncryptedSessionId == null || _current == null)
            return;
        try
        {
            SetStatus("requesting keys from your other devices…");
            await _client.Crypto.RequestRoomKeyAsync(_current.Id,
                row.EncryptedSessionId, row.EncryptedSenderKey ?? "",
                force: true);
            SetStatus("key request sent — approve it on another "
                + "signed-in device if it asks");
        }
        catch (Exception ex)
        {
            SetStatus("⚠ key request failed: " + ex.Message);
        }
    }

    // SAS verification panel: request accept/decline, emoji +
    // decimal comparison, done/cancelled state.
    private void RenderVerification(E2ee.VerificationState state)
    {
        var body = new List<UIElement>
        {
            Text(state.Detail),
            E2eeSub($"peer: {state.PeerUser} · device {state.PeerDevice}"),
        };
        switch (state.Stage)
        {
            case "requested" when !state.Initiator:
                body.Add(E2eeButton("Accept verification", () =>
                    _client.Crypto.AcceptVerificationRequestAsync(state)));
                body.Add(E2eeButton("Decline", () =>
                    _client.Crypto.CancelVerificationAsync(state)));
                break;
            case "sas":
            {
                if (state.EmojiIndices.Length == 7)
                {
                    var emojiLine = string.Join("  ",
                        state.EmojiIndices.Select(i =>
                            MatrixCrypto.SasEmoji[i].Emoji));
                    var namesLine = string.Join(" · ",
                        state.EmojiIndices.Select(i =>
                            MatrixCrypto.SasEmoji[i].Name));
                    body.Add(new TextBlock
                    {
                        Text = emojiLine,
                        FontSize = 28,
                        TextWrapping = TextWrapping.Wrap,
                    });
                    body.Add(E2eeSub(namesLine));
                }
                if (state.Decimals.Length == 3)
                    body.Add(Text(string.Join("  ",
                        state.Decimals.Select(d => d.ToString()))));
                body.Add(E2eeSub("Do these match on the other session?"));
                body.Add(E2eeButton("✓ They match", () =>
                    _client.Crypto.ConfirmSasMatchAsync(state)));
                body.Add(E2eeButton("✗ They don't match", () =>
                    _client.Crypto.CancelVerificationAsync(state,
                        "m.mismatched_sas", "SAS did not match")));
                break;
            }
            case "done":
                body.Add(Text("✓ Verified. Secrets were requested "
                    + "from that device if it is one of yours."));
                break;
            case "cancelled":
                body.Add(Text("Verification cancelled."));
                break;
            default:
                body.Add(E2eeSub("waiting…"));
                body.Add(E2eeButton("Cancel verification", () =>
                    _client.Crypto.CancelVerificationAsync(state)));
                break;
        }
        ShowPanel("🔐 Verify session", body, "verification");
    }
}
