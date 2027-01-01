import 'package:flutter/material.dart';

import 'loopback_page.dart';
import 'matrix.dart';
import 'shell.dart';
import 'soak_page.dart';

// Eleflant slice: 10k rich variable-height timeline rows.
// Measures nothing by itself; CI/device runs add frame timing.
// LiveKit dependency is resolved in pubspec to prove pub.dev +
// native plugin build on Windows/Android; call join is next slice
// (needs real Element Call room + devices for acoustic test).

void main(List<String> args) {
  // --soak[=<fixture dir>] starts straight into media soak mode.
  final soak = args.where((a) => a == '--soak' || a.startsWith('--soak='));
  runApp(EleflantApp(
    soakDir: soak.isEmpty
        ? null
        : (soak.first.contains('=') ? soak.first.split('=').last : ''),
  ));
}

class EleflantApp extends StatelessWidget {
  const EleflantApp({super.key, this.soakDir});
  final String? soakDir; // non-null: soak mode ('' = auto-find fixture)
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Eleflant',
        theme: ThemeData.dark(useMaterial3: true),
        home: soakDir != null
            ? SoakPage(argDir: soakDir!.isEmpty ? null : soakDir)
            : const LoginGate(),
      );
}

class TimelinePage extends StatefulWidget {
  const TimelinePage({super.key});
  @override
  State<TimelinePage> createState() => _TimelinePageState();
}

class _TimelinePageState extends State<TimelinePage> {
  final _controller = ScrollController();
  final _composer = TextEditingController();
  static const _count = 10000;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Timeline 10k'), actions: [
        IconButton(
          icon: const Icon(Icons.photo_library),
          tooltip: 'Media soak (fixture beside exe)',
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const SoakPage()),
          ),
        ),
        IconButton(
          icon: const Icon(Icons.volume_up),
          tooltip: 'Acoustic volume loopback',
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const LoopbackPage()),
          ),
        ),
      ]),
      body: Column(children: [
        Expanded(
          child: ListView.builder(
            controller: _controller,
            reverse: true,
            itemCount: _count,
            itemBuilder: (context, i) => _row(_count - 1 - i),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(8),
          child: TextField(
            controller: _composer,
            decoration: const InputDecoration(
              hintText: 'Message (IME/composer probe)',
              border: OutlineInputBorder(),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _row(int i) {
    final kind = i % 7;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        CircleAvatar(radius: 16, child: Text('${i % 26}')),
        const SizedBox(width: 10),
        Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('user${i % 97}  12:${(i % 60).toString().padLeft(2, '0')}',
                style: const TextStyle(fontWeight: FontWeight.bold)),
            if (kind == 3)
              Container(
                height: 120 + (i % 5) * 40,
                color: Colors.blueGrey.shade800,
                alignment: Alignment.center,
                child: Text('image placeholder $i'),
              )
            else
              Text('Message $i ' * (1 + i % 9)),
            if (kind == 5)
              const Wrap(spacing: 6, children: [
                Chip(label: Text('👍 3')),
                Chip(label: Text('❤️ 1')),
              ]),
            if (kind == 6)
              const Text('↩ reply to earlier message',
                  style: TextStyle(color: Colors.grey)),
          ]),
        ),
      ]),
    );
  }
}

class LoginGate extends StatefulWidget {
  const LoginGate({super.key});
  @override
  State<LoginGate> createState() => _LoginGateState();
}

class _LoginGateState extends State<LoginGate> {
  final _client = MatrixClient();
  final _server = TextEditingController(text: 'matrix.org');
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _ready = false;
  bool _busy = false;
  bool _showPassword = false;
  String _busyLabel = 'Signing in…';
  String? _error;

  @override
  void initState() {
    super.initState();
    _client.restore().then((_) {
      if (mounted) setState(() => _ready = true);
    }).catchError((Object e) {
      if (mounted) {
        setState(() {
          _ready = true;
          _error = '$e';
        });
      }
    });
  }

  Future<void> _runLogin(Future<void> Function() action, String label) async {
    setState(() {
      _busy = true;
      _busyLabel = label;
      _error = null;
    });
    try {
      await action();
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) {
        setState(() => _error = '$e'.replaceFirst(RegExp(r'^Exception: '), ''));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loginSso() => _runLogin(
      () => _client.login(_server.text), 'Waiting for browser sign-in…');

  Future<void> _loginPassword() => _runLogin(
      () => _client.loginPassword(_server.text, _username.text, _password.text),
      'Signing in…');

  @override
  void dispose() {
    _server.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_client.session != null) {
      return ShellPage(client: _client, onLogout: () => setState(() {}));
    }
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.forum, size: 64, color: Colors.teal),
              const SizedBox(height: 16),
              const Text('Eleflant',
                  style: TextStyle(fontSize: 32, fontWeight: FontWeight.w700)),
              const Text('Read-only test build. Sending disabled.'),
              const SizedBox(height: 24),
              TextField(
                controller: _server,
                enabled: !_busy,
                autocorrect: false,
                decoration: const InputDecoration(
                    labelText: 'Homeserver', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _username,
                enabled: !_busy,
                autocorrect: false,
                autofillHints: const [AutofillHints.username],
                decoration: const InputDecoration(
                    labelText: 'Username',
                    hintText: '@you:matrix.org',
                    border: OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _password,
                enabled: !_busy,
                obscureText: !_showPassword,
                autofillHints: const [AutofillHints.password],
                onSubmitted: (_) {
                  if (!_busy) _loginPassword();
                },
                decoration: InputDecoration(
                    labelText: 'Password',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      tooltip:
                          _showPassword ? 'Hide password' : 'Show password',
                      icon: Icon(_showPassword
                          ? Icons.visibility_off
                          : Icons.visibility),
                      onPressed: () =>
                          setState(() => _showPassword = !_showPassword),
                    )),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _busy ? null : _loginPassword,
                icon: _busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.login),
                label: Text(_busy ? _busyLabel : 'Sign in'),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _busy ? null : _loginSso,
                icon: const Icon(Icons.open_in_browser),
                label: const Text('Sign in with SSO'),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Text(_error!,
                      style: const TextStyle(color: Colors.redAccent)),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}
