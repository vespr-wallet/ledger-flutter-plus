import "dart:async";

import "package:flutter/services.dart";
import "package:ledger_usb_plus/ledger_usb.dart";
import "package:ledger_usb_plus/usb_device.dart";
import "package:universal_platform/universal_platform.dart";

import "../../ledger_flutter_plus.dart" hide LedgerOperation;
import "../concurrency/request_queue.dart";
import "../operations/ledger_operations.dart";
import "../utils/ledger_exception_utils.dart";

class LedgerUsbManager extends ConnectionManager {
  bool _disposed = false;

  final _ledgerUsb = LedgerUsb();

  /// ledger_usb_plus drives one open device, shared by every [LedgerConnection] made from this manager. Each
  /// connection already queues its own requests, but two connections could still exchange at the same time and read
  /// each other's reply packets, so exchanges also run one at a time here, in call order.
  RequestQueue _exchanges = RequestQueue();

  LedgerUsbManager();

  /// Fails the running exchange's caller and every queued exchange with [ConnectionLostException], and starts a
  /// fresh queue for the next session. The running exchange itself ends when the device closes.
  void _failExchanges() {
    final exchanges = _exchanges;
    _exchanges = RequestQueue();
    exchanges.dispose(failRunningWith: ConnectionLostException(connectionType: connectionType));
  }

  @override
  Future<void> connect(LedgerDevice device) async {
    if (_disposed) throw LedgerManagerDisposedException(connectionType);

    try {
      final usbDevice = UsbDevice.fromIdentifier(device.id);
      await _ledgerUsb.requestPermission(usbDevice);
      await _ledgerUsb.open(usbDevice);
    } on PlatformException catch (ex) {
      throw LedgerExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override
  Future<void> disconnect(String deviceId) async {
    if (_disposed) throw LedgerManagerDisposedException(connectionType);

    _failExchanges();
    try {
      await _ledgerUsb.close();
    } on PlatformException catch (ex) {
      throw LedgerExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override
  Future<T> sendRawOperation<T>(
    LedgerDevice device,
    LedgerRawOperation<T> operation,
    LedgerTransformer? transformer,
  ) async {
    if (_disposed) throw LedgerManagerDisposedException(connectionType);

    try {
      final writer = ByteDataWriter();
      final apdus = await operation.write(writer);
      if (_disposed) throw ConnectionLostException(connectionType: connectionType);
      final response = await _exchanges.enqueueRequest(() => _ledgerUsb.exchange(apdus));
      final reader = ByteDataReader();
      if (transformer != null) {
        final transformed = await transformer.onTransform(response);
        reader.add(transformed);
      } else {
        reader.add(response.expand((e) => e).toList());
      }

      return await operation.read(reader);
    } on PlatformException catch (ex) {
      throw LedgerExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override // TODO this may need to be implemented
  Stream<BleConnectionState> deviceStateChanges(String deviceId) {
    if (_disposed) throw LedgerManagerDisposedException(connectionType);

    return const Stream.empty();
  }

  @override
  Future<List<LedgerDevice>> get devices async {
    if (_disposed) throw LedgerManagerDisposedException(connectionType);

    try {
      final ledgerUsbDevices = await _ledgerUsb.listDevices();
      return ledgerUsbDevices //
          .map(LedgerDevice.usb)
          .toList();
    } on PlatformException catch (ex) {
      throw LedgerExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override
  Future<AvailabilityState> get status async =>
      UniversalPlatform.isIOS ? AvailabilityState.unsupported : AvailabilityState.poweredOn;

  @override
  Stream<AvailabilityState> get statusStateChanges {
    if (_disposed) throw LedgerManagerDisposedException(connectionType);

    return const Stream.empty();
  }

  @override
  final ConnectionType connectionType = ConnectionType.usb;

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;

    _failExchanges();
    try {
      await _ledgerUsb.close();
    } on PlatformException catch (ex) {
      throw LedgerExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }
}
