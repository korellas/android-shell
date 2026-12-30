// Copyright 2026 Kenny Root
// SPDX-License-Identifier: Apache-2.0
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:android_shell_ui/ssh/app_session.dart';
import 'package:android_shell_ui/ssh/ssh_session.dart';

class FakeTransport extends SshSession {
  FakeTransport({
    required super.endpoints,
    required super.onOutput,
    required super.onState,
    required super.onError,
    required super.wantShell,
    required super.pty,
  });
  bool opened = false;
  final writes = <List<int>>[];
  Future<void> Function(FakeTransport)? onConnect;
  @override
  bool get sessionOpen => opened;
  @override
  Future<void> connect() async {
    await onConnect?.call(this);
    opened = true;
    onState?.call(SshSessionState.connected);
  }

  @override
  Future<void> write(List<int> bytes) async {
    writes.add(bytes);
  }

  @override
  Future<void> close() async {
    if (opened) onOutput(Uint8List.fromList(utf8.encode('tail')));
    opened = false;
    onState?.call(SshSessionState.closed);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppSshSession session;
  late List<FakeTransport> transports;
  late List<String> calls;
  late List<Map<String, Object?>> savedHosts;
  late Map<String, dynamic> prepared;
  late String hostKeyStatus;
  Future<Object?> platform(String method, Map<String, Object?> args) async {
    calls.add('$method:${args['final']}');
    switch (method) {
      case 'host.save':
        savedHosts.add(Map.of(args));
        return args;
      case 'ssh.decode':
        return utf8.decode((args['bytes'] as List).cast<int>());
      case 'ssh.encode':
        return Uint8List.fromList(utf8.encode(args['text'] as String));
      case 'ssh.checkHost':
        expect(args['fingerprint'], 'SHA256:${List.filled(43, 'A').join()}');
        return {'status': hostKeyStatus};
      case 'ssh.saveHost':
        throw StateError('changed host keys must never be saved inline');
      case 'ssh.closeCodec':
        return null;
      default:
        throw StateError(method);
    }
  }

  AppSshSession create({
    Future<void> Function(FakeTransport)? connect,
    Future<List<SSHIdentity>> Function({required int id})? loadIdentities,
  }) => AppSshSession(
    id: 7,
    prepared: prepared,
    platform: platform,
    onChanged: () {},
    loadStoredIdentities: loadIdentities,
    transportFactory:
        ({
          required endpoints,
          required onOutput,
          required onState,
          required onError,
          required wantShell,
          required pty,
        }) {
          final transport = FakeTransport(
            endpoints: endpoints,
            onOutput: onOutput,
            onState: onState,
            onError: onError,
            wantShell: wantShell,
            pty: pty,
          )..onConnect = connect;
          transports.add(transport);
          return transport;
        },
  );
  setUp(() {
    transports = [];
    calls = [];
    savedHosts = [];
    hostKeyStatus = 'changed';
    prepared = {
      'host': {
        'id': 3,
        'hostname': 'localhost',
        'port': 22,
        'username': 'user',
        'nickname': 'test',
        'wantSession': true,
      },
      'profile': {'encoding': 'UTF-8', 'inlineImages': 'off'},
    };
  });
  tearDown(() async {
    await session.dispose();
  });
  test(
    'login log is visible while connecting and hidden after success',
    () async {
      final ready = Completer<void>();
      session = create(connect: (_) => ready.future);
      final connecting = session.connect();
      await Future<void>.delayed(Duration.zero);
      expect(session.record['connectionLog'], isNotEmpty);
      expect(session.sessionOpen, false);
      final endpoint = transports.single.endpoints.single;
      final snapshot = session.record;
      endpoint.onProgress!('SSH 연결 협상 중');
      endpoint.onBanner!('Authorized users only');
      expect(session.record['connectionLog'], contains('SSH 연결 협상 중'));
      expect(
        session.record['connectionLog'],
        contains('Authorized users only'),
      );
      expect(snapshot['connectionLog'], isNot(contains('SSH 연결 협상 중')));
      ready.complete();
      await connecting;
      endpoint.onProgress!('late progress');
      expect(session.record['connectionLog'], isNull);
      expect(session.sessionOpen, true);
      await session.disconnect();
      expect(session.record['connectionLog'], isNull);
    },
  );
  test('connection stages follow host verification', () async {
    final ready = Completer<void>();
    session = create(connect: (_) => ready.future);
    final connecting = session.connect();
    await Future<void>.delayed(Duration.zero);
    expect(session.record['connectionPhase'], 'server');
    final endpoint = transports.single.endpoints.single;
    final accepted = await endpoint.verifyHostKey(
      'ssh-ed25519',
      Uint8List.fromList(utf8.encode('SHA256:${List.filled(43, 'A').join()}')),
    );
    expect(accepted, isFalse);
    expect(session.record['connectionPhase'], 'hostKey');
    expect(session.record['connectionDurations'], contains('server'));
    ready.complete();
    await connecting;
    expect(session.record['connectionPhase'], 'ready');
  });
  test(
    'new host trust uses a fingerprint sheet and advances only after acceptance',
    () async {
      final ready = Completer<void>();
      var saved = false;
      session = AppSshSession(
        id: 7,
        prepared: prepared,
        onChanged: () {},
        platform: (method, args) async {
          if (method == 'ssh.checkHost') return {'status': 'unknown'};
          if (method == 'ssh.saveHost') {
            saved = true;
            return null;
          }
          return platform(method, args);
        },
        transportFactory:
            ({
              required endpoints,
              required onOutput,
              required onState,
              required onError,
              required wantShell,
              required pty,
            }) {
              final transport = FakeTransport(
                endpoints: endpoints,
                onOutput: onOutput,
                onState: onState,
                onError: onError,
                wantShell: wantShell,
                pty: pty,
              )..onConnect = (_) => ready.future;
              transports.add(transport);
              return transport;
            },
      );
      final connecting = session.connect();
      await Future<void>.delayed(Duration.zero);
      final verify = transports.single.endpoints.single.verifyHostKey(
        'ssh-ed25519',
        Uint8List.fromList(utf8.encode('SHA256:example')),
      );
      await Future<void>.delayed(Duration.zero);
      expect(session.prompts.single['type'], 'hostKey');
      expect(session.prompts.single['sha256'], 'SHA256:example');
      expect(saved, isFalse);
      session.respond(session.prompts.single['token'] as String, true);
      expect(await verify, isTrue);
      expect(saved, isTrue);
      expect(session.record['connectionPhase'], 'authentication');
      ready.complete();
      await connecting;
      await session.disconnect();
      expect(
        await transports.single.endpoints.single.verifyHostKey(
          'ssh-ed25519',
          Uint8List(0),
        ),
        isFalse,
      );
    },
  );
  test('failed login keeps its log and error for inspection', () async {
    session = create(
      connect: (_) async => throw const SocketException('Connection refused'),
    );
    await session.connect();
    expect(session.ended, true);
    expect(session.record['connectionLog'], isNotEmpty);
    expect(
      session.record['progress']['message'],
      contains('Connection refused'),
    );
  });
  test(
    'reconnecting resets the login log and ignores stale progress',
    () async {
      session = create(
        connect: (transport) async {
          if (transports.length == 1) {
            transport.endpoints.single.onProgress!('failed attempt');
            throw const SocketException('Connection refused');
          }
          transports.first.endpoints.single.onProgress!('stale progress');
          expect(session.record['connectionLog'], ['SSH 로그인 준비 중']);
        },
      );
      await session.connect();
      expect(session.record['connectionLog'], contains('failed attempt'));
      await session.connect();
      expect(session.sessionOpen, true);
      expect(session.record['connectionLog'], isNull);
    },
  );
  test('transport logs negotiation before a rejected SSH handshake', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <Socket>[];
    final listener = server.listen((socket) {
      sockets.add(socket);
      socket.write('SSH-1.5-unsupported\r\n');
    });
    addTearDown(() async {
      for (final socket in sockets) {
        socket.destroy();
      }
      await listener.cancel();
      await server.close();
    });
    prepared['host']['port'] = server.port;
    session = AppSshSession(
      id: 7,
      prepared: prepared,
      platform: platform,
      onChanged: () {},
    );
    await session.connect();
    await session.disconnect();
    expect(session.ended, true);
    expect(session.record['connectionLog'], [
      'SSH 로그인 준비 중',
      'localhost:${server.port} 연결 중',
      'SSH 연결 협상 중',
    ]);
    expect(session.record['progress']['state'], 'ERROR');
  });
  test(
    'remote terminal control sequences cannot access the clipboard',
    () async {
      session = create();

      expect(session.terminal.onClipboardStore, isNotNull);
      expect(session.terminal.onClipboardQuery, isNotNull);
      expect(session.terminal.clipboardDecoder, isNotNull);
      expect(session.terminal.clipboardDecoder!('c', 'c2VjcmV0'), isNull);
      expect(
        await Future<String?>.value(session.terminal.onClipboardQuery!('c')),
        isNull,
      );

      session.terminal.write('\x1b]52;c;?\x07');
      session.terminal.write('\x1b]52;c;c2VjcmV0\x07');
      session.terminal.write(
        '\x1b]1337;CopyToClipboard=c\x07secret\x1b]1337;EndCopy\x07',
      );
      session.terminal.write('\x1b]5522;type=write;c2VjcmV0\x07');
      await Future<void>.delayed(Duration.zero);

      expect(transports, isEmpty);
    },
  );
  test('legacy SOCKS4 startup cannot abort a valid SSH connection', () async {
    prepared['forwards'] = [
      {'id': 8, 'type': 'dynamic4', 'startEnabled': true},
    ];
    session = create();
    await session.connect();
    expect(session.sessionOpen, true);
    expect(session.forwards.single['startEnabled'], false);
    expect(session.forwards.single['enabled'], false);
    await expectLater(session.setForward(8, true), throwsUnsupportedError);
  });
  test(
    'serializes codec work, preserves final output and terminal across reconnect',
    () async {
      session = create();
      await session.connect();
      final terminal = session.terminal;
      transports.single.onOutput(Uint8List.fromList(utf8.encode('first')));
      transports.single.onOutput(Uint8List.fromList(utf8.encode('second')));
      await session.invoke('session.sendText', {'text': 'hello'});
      expect(utf8.decode(transports.single.writes.single), 'hello');
      await session.disconnect();
      expect(terminal.buffer.getText(), contains('firstsecondtail'));
      expect(calls.where((call) => call.startsWith('ssh.decode')).toList(), [
        'ssh.decode:false',
        'ssh.decode:false',
        'ssh.decode:false',
        'ssh.decode:true',
      ]);
      expect(calls.last, 'ssh.closeCodec:null');
      await session.reconnect();
      expect(identical(session.terminal, terminal), true);
      expect(transports.length, 2);
    },
  );
  test('changed host key is rejected without prompting or saving', () async {
    session = create(
      connect: (transport) async {
        expect(
          await transport.endpoints.single.verifyHostKey(
            'ssh-ed25519',
            Uint8List.fromList(
              utf8.encode('SHA256:${List.filled(43, 'A').join()}'),
            ),
          ),
          false,
        );
      },
    );
    await session.connect();
    expect(session.prompts, isEmpty);
    expect(calls.any((call) => call.startsWith('ssh.saveHost')), false);
  });
  test(
    'cancel authentication closes entire session and rejects stale answer',
    () async {
      session = create(
        connect: (transport) async {
          await transport.endpoints.single.onPassword!();
        },
      );
      final connecting = session.connect();
      while (session.prompts.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      final token = session.prompts.single['token'] as String;
      session.respond(token, null);
      await connecting;
      await session.disconnect();
      expect(session.ended, true);
      expect(session.respond(token, 'late'), false);
    },
  );
  test(
    'only remote directory hints for this host set the file browser path',
    () async {
      session = create();
      await session.connect();
      session.terminal.write('\x1b]7;file://localhost/home/my%20dir\x07');
      expect(session.record['currentDirectory'], '/home/my dir');
      session.terminal.write('\x1b]7;file://other/home\x07');
      expect(session.record.containsKey('currentDirectory'), isFalse);
    },
  );
  test(
    'scans URLs with shared terminal syntax and punctuation trimming',
    () async {
      session = create();
      await session.connect();
      transports.single.onOutput(
        Uint8List.fromList(
          utf8.encode(
            'https://example.org/a. example.org 127.0.0.1:8080/path! (test.example:8080/a).',
          ),
        ),
      );
      expect(await session.invoke('session.urls', {}), [
        'https://example.org/a',
        'example.org',
        '127.0.0.1:8080/path',
        'test.example:8080/a',
      ]);
    },
  );
  test(
    'sendText sends literal bytes independently of sticky modifiers',
    () async {
      session = create();
      await session.connect();
      await session.invoke('session.modifier', {'code': 1, 'sticky': true});
      await session.invoke('session.sendText', {'text': 'c'});
      expect(utf8.decode(transports.single.writes.single), 'c');
    },
  );
  test('biometric key loads without an extra app confirmation', () async {
    prepared['host']['pubkeyId'] = 4;
    prepared['keys'] = [
      {'id': 4, 'nickname': 'protected', 'biometric': true},
    ];
    var loaded = false;
    session = create(
      loadIdentities: ({required id}) async {
        expect(id, 4);
        loaded = true;
        return [];
      },
      connect: (transport) async {
        await transport.endpoints.single.loadIdentities!();
      },
    );
    final connecting = session.connect();
    await Future<void>.delayed(Duration.zero);
    expect(session.prompts, isEmpty);
    await connecting;
    expect(loaded, true);
  });

  test('any-key mode tries every native-filtered protected key', () async {
    prepared['host']['pubkeyId'] = -1;
    prepared['keys'] = [
      {'id': 4, 'nickname': 'first', 'biometric': true, 'loaded': false},
      {'id': 5, 'nickname': 'second', 'biometric': true, 'loaded': false},
    ];
    final loaded = <int>[];
    session = create(
      loadIdentities: ({required id}) async {
        loaded.add(id);
        return [];
      },
      connect: (transport) async {
        await transport.endpoints.single.loadIdentities!();
      },
    );
    await session.connect();
    expect(loaded, [4, 5]);
  });

  test('key confirmation is deferred and denial skips only that key', () async {
    prepared['host']['pubkeyId'] = 4;
    prepared['keys'] = [
      {'id': 4, 'nickname': 'protected', 'confirmation': true},
    ];
    session = create(
      connect: (transport) async {
        expect(session.prompts, isEmpty);
        expect(await transport.endpoints.single.loadIdentities!(), isEmpty);
      },
    );
    final connecting = session.connect();
    while (session.prompts.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    session.respond(session.prompts.single['token'] as String, false);
    await connecting;
    expect(session.connected, true);
    expect(calls.any((call) => call.startsWith('ssh.keyMaterial')), false);
  });

  group('selected passkey-protected SSH key', () {
    setUp(() {
      hostKeyStatus = 'match';
      prepared['host']['pubkeyId'] = 4;
      prepared['keys'] = [
        {'id': 4, 'passkeyWrapped': true},
      ];
      prepared['passkeyKeyOnly'] = true;
      prepared['passkeyOnly'] = true;
    });

    for (final interactive in [false, true]) {
      test('prompts for manual input (interactive: $interactive)', () async {
        if (interactive) {
          prepared['password'] = 'old-secret';
        } else {
          prepared['legacyPassword'] = true;
        }
        Object? answer;
        session = create(
          connect: (transport) async {
            final endpoint = transport.endpoints.single;
            await endpoint.verifyHostKey(
              'ssh-ed25519',
              Uint8List.fromList(
                utf8.encode('SHA256:${List.filled(43, 'A').join()}'),
              ),
            );
            answer = interactive
                ? await endpoint.onInteractive!(
                    SSHUserInfoRequest('', '', [
                      SSHUserInfoPrompt('Password:', false),
                    ]),
                  )
                : await endpoint.onPassword!();
          },
        );
        final connecting = session.connect();
        await Future<void>.delayed(Duration.zero);
        expect(
          transports.single.endpoints.single.preferredAuthMethods,
          isNull,
          reason: 'Allow the normal SSH methods offered by the server',
        );
        final prompt = session.prompts.single;
        expect(prompt['password'], isTrue);
        expect(prompt['canSavePassword'], isFalse);
        session.respond(prompt['token'] as String, 'typed');
        await connecting;
        expect(answer, interactive ? ['typed'] : 'typed');
        expect(calls, isNot(contains(startsWith('ssh.legacyPassword'))));
        expect(savedHosts, isEmpty);
      });
    }

    test('declining the selected key stops authentication', () async {
      prepared['keys'].single['confirmation'] = true;
      session = create(
        connect: (transport) async {
          await transport.endpoints.single.loadIdentities!();
        },
      );
      final connecting = session.connect();
      await Future<void>.delayed(Duration.zero);
      session.respond(session.prompts.single['token'] as String, false);
      await connecting;
      expect(session.record['disconnectReason'], 'USER_REQUESTED');
      expect(session.connected, isFalse);
      expect(session.prompts, isEmpty);
    });
  });

  for (final succeeds in [true, false]) {
    test(
      'typed password is saved only after successful authentication ($succeeds)',
      () async {
        session = create(
          connect: (transport) async {
            expect(
              await transport.endpoints.single.onPassword!(),
              'typed-secret',
            );
            expect(savedHosts, isEmpty);
            if (!succeeds) throw SSHAuthFailError('rejected');
          },
        );
        final connecting = session.connect();
        while (session.prompts.isEmpty) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(session.prompts.single['canSavePassword'], isTrue);
        session.respond(session.prompts.single['token'] as String, {
          'value': 'typed-secret',
          'savePassword': true,
        });
        await connecting;
        expect(
          savedHosts,
          succeeds
              ? [
                  {'id': 3, 'password': 'typed-secret'},
                ]
              : isEmpty,
        );
      },
    );
  }
  test(
    'password cancellation and a rejected password followed by interactive auth never save',
    () async {
      session = create(
        connect: (transport) async {
          await transport.endpoints.single.onPassword!();
          await transport.endpoints.single.onInteractive!(
            SSHUserInfoRequest('', '', []),
          );
        },
      );
      final connecting = session.connect();
      while (session.prompts.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      session.respond(session.prompts.single['token'] as String, {
        'value': 'rejected-secret',
        'savePassword': true,
      });
      await connecting;
      expect(savedHosts, isEmpty);
      await session.disconnect();
      final again = session.connect();
      while (session.prompts.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      session.respond(session.prompts.single['token'] as String, null);
      await again;
      expect(savedHosts, isEmpty);
    },
  );
  test(
    'saved password used once across hidden keyboard and password requests',
    () async {
      prepared['password'] = 'saved';
      session = create(
        connect: (transport) async {
          final endpoint = transport.endpoints.single;
          expect(
            await endpoint.onInteractive!(
              SSHUserInfoRequest('', '', [
                SSHUserInfoPrompt('Password:', false),
              ]),
            ),
            ['saved'],
          );
          expect(await endpoint.onPassword!(), 'saved');
          expect(await endpoint.onPassword!(), 'typed');
        },
      );
      final connecting = session.connect();
      while (session.prompts.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      session.respond(session.prompts.single['token'] as String, 'typed');
      await connecting;
    },
  );
  test(
    'direct reuse closes each new transport and refreshes disconnected config',
    () async {
      session = create();
      await session.connect();
      await session.disconnect();
      expect(transports.first.opened, isFalse);
      session.refreshPrepared({
        ...prepared,
        'host': {...prepared['host'] as Map, 'hostname': 'updated'},
      });
      await session.connect();
      expect(transports.last.endpoints.single.host, 'updated');
      expect(() => session.refreshPrepared(prepared), throwsStateError);
      await session.disconnect();
      expect(transports.last.opened, isFalse);
      expect(session.ended, isTrue);
    },
  );
}
