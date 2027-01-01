import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'matrix.dart';
import 'shell.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const EleflantApp());
}

class EleflantApp extends StatelessWidget {
  const EleflantApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Eleflant',
        theme: ThemeData.dark(useMaterial3: true),
        home: const LoginGate(),
      );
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
              const Text('Sending is disabled for now.'),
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
