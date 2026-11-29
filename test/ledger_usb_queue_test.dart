import "dart:async";

import "package:flutter/services.dart";
import "package:flutter_test/flutter_test.dart";
import "package:ledger_flutter_plus/ledger_flutter_plus.dart";
import "package:ledger_flutter_plus/ledger_flutter_plus_dart.dart";
import "package:ledger_usb_plus/ledger_usb_platform_interface.dart";
import "package:ledger_usb_plus/usb_device.dart";

const _device = LedgerDevice(
  id: "usb-device",
  name: "test",
  connectionType: ConnectionType.usb,
  deviceInfo: LedgerDeviceType.nanoX,
);

/// One open Ledger over USB. Replies only when the test says so, and records how many exchanges were in flight at once.
class _UsbPlatform extends LedgerUsbPlatform {
  /// Like ledger_usb_plus 1.1.1's WebUSB backend: a read waiting when the device closes never returns.
  bool readsHangOnClose = false;

  /// Channels of exchanges sent but not answered yet, oldest first.
  final _unanswered = <int>[];
  final _reads = <Completer<Uint8List?>>[];
  int maxInFlight = 0;

  /// Emits the number of reads started so far each time one starts. Every reply here is one frame, so this counts
  /// the exchanges that have sent their request and wait for the reply.
  final reading = StreamController<int>.broadcast(sync: true);
  int readCount = 0;

  /// Answers the oldest unanswered exchange with [apdu] in a single 64-byte frame.
  Future<void> reply(List<int> apdu) async {
    final read = await _nextRead();
    final channel = _unanswered.removeAt(0);
    final frame = Uint8List(64)
      ..setAll(0, [channel >> 8, channel & 0xff, 0x05, 0, 0, apdu.length >> 8, apdu.length & 0xff, ...apdu]);
    read.complete(frame);
  }

  /// Fails the oldest unanswered exchange's read, like an unplug or a USB error.
  Future<void> failRead() async {
    final read = await _nextRead();
    _unanswered.removeAt(0);
    read.completeError(PlatformException(code: "0", message: "transferIn failed"));
  }

  Future<Completer<Uint8List?>> _nextRead() async {
    while (_reads.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    return _reads.removeAt(0);
  }

  @override
  Future<int> transferOut(Uint8List data, int timeout) async {
    final isFirstBlock = data[3] == 0 && data[4] == 0;
    if (isFirstBlock) {
      _unanswered.add((data[0] << 8) | data[1]);
      if (_unanswered.length > maxInFlight) maxInFlight = _unanswered.length;
    }
    return data.length;
  }

  @override
  Future<Uint8List?> transferIn(int packetSize, int timeout) {
    final read = Completer<Uint8List?>();
    _reads.add(read);
    reading.add(++readCount);
    return read.future;
  }

  @override
  Future<bool> close() async {
    if (!readsHangOnClose) {
      for (final read in _reads) {
        read.completeError(PlatformException(code: "0", message: "connectionLost"));
      }
    }
    _reads.clear();
    _unanswered.clear();
    return true;
  }

  @override
  Future<List<UsbDevice>> getDevices() async => [];

  @override
  Future<bool> requestPermission(UsbDevice usbDevice) async => true;

  @override
  Future<bool> open(UsbDevice usbDevice) async => true;
}

/// Sends [apdu] and returns the reply's bytes.
class _EchoOperation extends LedgerRawOperation<List<int>> {
  final List<int> apdu;

  _EchoOperation(this.apdu);

  @override
  Future<List<Uint8List>> write(ByteDataWriter writer) async => [Uint8List.fromList(apdu)];

  @override
  Future<List<int>> read(ByteDataReader reader) async => reader.read(reader.remainingLength);
}

void main() {
  late _UsbPlatform platform;
  late LedgerUsbManager manager;

  setUp(() {
    platform = _UsbPlatform();
    LedgerUsbPlatform.instance = platform;
    manager = LedgerUsbManager();
  });

  tearDown(() async {
    await platform.reading.close();
  });

  // Two connections to the same device, e.g. two screens of the app, each with its own per-connection queue.
  Future<(LedgerConnection, LedgerConnection)> connectTwice() async {
    await manager.connect(_device);
    return (LedgerConnection(manager, _device), LedgerConnection(manager, _device));
  }

  Future<void> waitForReads(int count) async {
    if (platform.readCount >= count) return;
    await platform.reading.stream.firstWhere((reads) => reads >= count);
  }

  test("two concurrent exchanges run one after the other, in call order", () async {
    final (a, b) = await connectTwice();

    final first = a.sendOperation(_EchoOperation([1]));
    final second = b.sendOperation(_EchoOperation([2]));

    await waitForReads(1);
    await platform.reply([0xaa]);
    expect(await first, [0xaa]);

    await waitForReads(2);
    await platform.reply([0xbb]);
    expect(await second, [0xbb]);

    expect(platform.maxInFlight, 1);
  });

  test("a failing exchange does not block the next one", () async {
    final (a, b) = await connectTwice();

    final first = a.sendOperation(_EchoOperation([1]));
    final second = b.sendOperation(_EchoOperation([2]));
    final firstFailed = expectLater(first, throwsA(isA<LedgerDeviceException>()));

    await waitForReads(1);
    await platform.failRead();
    await firstFailed;

    await waitForReads(2);
    await platform.reply([0xbb]);
    expect(await second, [0xbb]);
    expect(platform.maxInFlight, 1);
  });

  test("disconnecting fails the running and queued exchanges, even when the device read hangs", () async {
    platform.readsHangOnClose = true;
    final (a, b) = await connectTwice();

    final running = a.sendOperation(_EchoOperation([1]));
    final queued = b.sendOperation(_EchoOperation([2]));
    final runningFailed = expectLater(running, throwsA(isA<ConnectionLostException>()));
    final queuedFailed = expectLater(queued, throwsA(isA<ConnectionLostException>()));
    await waitForReads(1);

    await a.disconnect();
    await runningFailed;
    await queuedFailed;
  });

  test("after a disconnect, the next session's exchanges run", () async {
    final (a, b) = await connectTwice();
    final running = expectLater(a.sendOperation(_EchoOperation([1])), throwsA(isA<ConnectionLostException>()));
    final queued = expectLater(b.sendOperation(_EchoOperation([2])), throwsA(isA<ConnectionLostException>()));
    await waitForReads(1);
    await a.disconnect();
    await running;
    await queued;

    await manager.connect(_device);
    final next = LedgerConnection(manager, _device).sendOperation(_EchoOperation([3]));
    await waitForReads(2);
    await platform.reply([0xcc]);
    expect(await next, [0xcc]);
  });

  test("disposing the manager fails the running and queued exchanges", () async {
    final (a, b) = await connectTwice();

    final running = a.sendOperation(_EchoOperation([1]));
    final queued = b.sendOperation(_EchoOperation([2]));
    final runningFailed = expectLater(running, throwsA(isA<ConnectionLostException>()));
    final queuedFailed = expectLater(queued, throwsA(isA<ConnectionLostException>()));
    await waitForReads(1);

    await manager.dispose();
    await runningFailed;
    await queuedFailed;
  });
}
