/// Zero-config tracing for Flutter apps sending to Ket (plan 21 §6.3), standalone until the full Flutter SDK (#137)
/// absorbs it.
library;

export 'src/tracing.dart' show KetTracing, KetSpan, KetNavigatorObserver;
