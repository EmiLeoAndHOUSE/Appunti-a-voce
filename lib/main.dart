import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:permission_handler/permission_handler.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:share_plus/share_plus.dart';

// Canale nativo per supporto auricolari Bluetooth (SCO / BLE), screen wake lock e start beep
const MethodChannel platformAudio = MethodChannel('appunti_a_voce/audio');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const VoiceDiaryApp());
}

// ==========================================
// FUNZIONI DI UTILITA CONDIVISE
// ==========================================
DateTime extractNoteDateTime(File file) {
  final name = file.uri.pathSegments.last;
  final match = RegExp(r'Nota_(\d{4})-(\d{2})-(\d{2})_(\d{2})-(\d{2})-(\d{2})\.txt').firstMatch(name);
  if (match != null) {
    return DateTime(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
      int.parse(match.group(4)!),
      int.parse(match.group(5)!),
      int.parse(match.group(6)!),
    );
  }
  return file.lastModifiedSync();
}

String formatNoteTime(DateTime date) {
  return "${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}:${date.second.toString().padLeft(2, '0')}";
}

String formatFileBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

String stripNoteWrapper(String raw) {
  return raw
      .replaceAll(RegExp(r'--- (NOTA VOCALE|APPUNTI VOCALI|INIZIO REGISTRAZIONE).*?---\n*', caseSensitive: false), '')
      .replaceAll(RegExp(r'--- (FINE NOTA|FINE REGISTRAZIONE).*?---\n*', caseSensitive: false), '')
      .trim();
}

String sanitizeForPdf(String input) {
  return input
      .replaceAll('€', 'EUR ')
      .replaceAll('’', "'")
      .replaceAll('‘', "'")
      .replaceAll('“', '"')
      .replaceAll('”', '"')
      .replaceAll('–', '-')
      .replaceAll('—', '-')
      .replaceAll('…', '...')
      .replaceAll(RegExp(r'[^\x00-\xFF]'), '');
}

class VoiceDiaryApp extends StatelessWidget {
  const VoiceDiaryApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Appunti a Voce',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF00796B),
          brightness: Brightness.light,
        ),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF8FAFC),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.white,
          elevation: 0,
          scrolledUnderElevation: 1,
          centerTitle: true,
          titleTextStyle: TextStyle(
            color: Color(0xFF0F172A),
            fontSize: 19,
            fontWeight: FontWeight.bold,
          ),
          iconTheme: IconThemeData(color: Color(0xFF0F172A)),
        ),
      ),
      home: const DaysHomeScreen(),
    );
  }
}

// ==========================================
// 1. SCHERMATA PRINCIPALE: GIORNI CON NOTE
// ==========================================
class DaysHomeScreen extends StatefulWidget {
  const DaysHomeScreen({super.key});

  @override
  State<DaysHomeScreen> createState() => _DaysHomeScreenState();
}

class _DaysHomeScreenState extends State<DaysHomeScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final stt.SpeechToText _speech = stt.SpeechToText();

  bool _isServiceEnabled = false;
  bool _isStarting = false;
  bool _isSessionActive = false;
  bool _isStopping = false;
  bool _isSpeechListening = false;

  bool _useBluetoothMic = true;
  bool _isBluetoothConnected = false;
  bool _isBluetoothAudioActive = false;
  String _bluetoothDeviceName = "";

  double _soundLevel = 0.0;
  String? _liveErrorMessage;

  File? _activeFile;
  Timer? _sessionTimer;
  Timer? _restartTimer;
  Timer? _watchdogTimer;
  Completer<void>? _stopCompleter;
  int _sessionSeconds = 0;

  String _pendingPhrase = "";
  final List<String> _finalizedPhrases = [];

  late AnimationController _pulseController;

  Map<String, List<File>> _groupedDays = {};
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1000),
    )..repeat(reverse: true);

    _initSpeechEngine();
    _refreshBluetoothStatus();
    _loadFilesFromStorage();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pulseController.dispose();
    _sessionTimer?.cancel();
    _restartTimer?.cancel();
    _watchdogTimer?.cancel();
    _speech.stop();
    _stopBluetoothAudio();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_isSessionActive) {
      _refreshBluetoothStatus();
    }
  }

  Future<void> _refreshBluetoothStatus() async {
    try {
      final res = await platformAudio.invokeMethod<dynamic>('getBluetoothStatus');
      if (res is Map && mounted) {
        setState(() {
          _isBluetoothConnected = res['connected'] == true;
          _bluetoothDeviceName = (res['deviceName'] ?? '').toString();
        });
      }
    } catch (_) {}
  }

  Future<void> _initSpeechEngine() async {
    _isServiceEnabled = await _speech.initialize(
      onStatus: _onSpeechStatus,
      onError: (err) {
        _watchdogTimer?.cancel();
        _commitPendingPhrase();

        if (_isStopping) {
          if (_stopCompleter != null && !_stopCompleter!.isCompleted) {
            _stopCompleter!.complete();
          }
          return;
        }

        if (!_isSessionActive) return;

        final msg = err.errorMsg.toLowerCase();
        // Errori normali di silenzio o nessuna parola: riavvio silenzioso e rapido
        if (msg.contains('timeout') || msg.contains('no_match')) {
          _scheduleListeningRestart(const Duration(milliseconds: 300));
          return;
        }

        if (mounted) {
          setState(() {
            if (msg.contains('network')) {
              _liveErrorMessage = 'Rete instabile: controllo connessione vocale...';
            } else if (msg.contains('audio')) {
              _liveErrorMessage = 'Flusso audio microfono interrotto, riconnessione...';
            } else if (!msg.contains('busy')) {
              _liveErrorMessage = 'Avviso vocale: ${err.errorMsg}';
            }
          });
        }

        final retryDelay = msg.contains('busy')
            ? const Duration(milliseconds: 900)
            : const Duration(milliseconds: 600);
        _scheduleListeningRestart(retryDelay);
      },
    );
    if (mounted) setState(() {});
  }

  void _commitPendingPhrase() {
    final text = _pendingPhrase.trim();
    if (text.isNotEmpty) {
      if (_finalizedPhrases.isEmpty || _finalizedPhrases.last != text) {
        if (_finalizedPhrases.isNotEmpty && text.startsWith(_finalizedPhrases.last)) {
          _finalizedPhrases[_finalizedPhrases.length - 1] = text;
        } else if (_finalizedPhrases.isNotEmpty && _finalizedPhrases.last.startsWith(text)) {
          // La frase gia memorizzata e' piu completa
        } else {
          _finalizedPhrases.add(text);
        }
      }
      _pendingPhrase = "";
    }
  }

  void _scheduleListeningRestart(Duration delay) {
    _restartTimer?.cancel();
    if (!_isSessionActive || _isStopping) return;
    _restartTimer = Timer(delay, () {
      if (_isSessionActive && !_isStopping) {
        _startListeningLoop();
      }
    });
  }

  void _onSpeechStatus(String status) {
    if (!mounted) return;
    if (status == 'listening') {
      _watchdogTimer?.cancel();
      setState(() => _isSpeechListening = true);
    } else if (status == 'notListening') {
      setState(() {
        _isSpeechListening = false;
        _soundLevel = 0.0;
      });
      // Non riavviamo subito su 'notListening' perche il motore sta ancora decodificando
      // le parole finali. Watchdog di sicurezza nel caso 'done' non arrivi.
      _watchdogTimer?.cancel();
      if (_isSessionActive && !_isStopping) {
        _watchdogTimer = Timer(const Duration(milliseconds: 2200), () {
          _commitPendingPhrase();
          _scheduleListeningRestart(const Duration(milliseconds: 250));
        });
      }
    } else if (status == 'done') {
      _watchdogTimer?.cancel();
      setState(() {
        _isSpeechListening = false;
        _soundLevel = 0.0;
      });
      _commitPendingPhrase();
      if (_isStopping && _stopCompleter != null && !_stopCompleter!.isCompleted) {
        _stopCompleter!.complete();
      } else if (_isSessionActive && !_isStopping) {
        _scheduleListeningRestart(const Duration(milliseconds: 280));
      }
    }
  }

  int get _currentWordCount {
    int count = 0;
    for (final p in _finalizedPhrases) {
      count += p.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
    }
    if (_pendingPhrase.isNotEmpty) {
      count += _pendingPhrase.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
    }
    return count;
  }

  // Riproduce il tono audio di START BEEP sul canale corretto (Bluetooth voice o notifica)
  Future<void> _playStartBeep({required bool bluetoothActive}) async {
    try {
      HapticFeedback.heavyImpact();
      await platformAudio.invokeMethod('playStartTone', {'bluetoothActive': bluetoothActive});
    } catch (_) {}
  }

  // Attiva microfono auricolari Bluetooth (SCO / BLE) e attende che il canale sia pronto
  Future<Map<String, dynamic>> _startBluetoothAudio({required bool useBluetooth}) async {
    try {
      final res = await platformAudio.invokeMethod<dynamic>(
        'startBluetoothSco',
        {'useBluetooth': useBluetooth},
      );
      if (res is Map) {
        return Map<String, dynamic>.from(res);
      }
    } catch (_) {}
    return {'active': false, 'connected': false, 'deviceName': '', 'mode': 'phone'};
  }

  // Disattiva microfono auricolari Bluetooth e ripristina audio normale
  Future<void> _stopBluetoothAudio() async {
    try {
      await platformAudio.invokeMethod('stopBluetoothSco');
    } catch (_) {}
  }

  Future<void> _loadFilesFromStorage() async {
    final directory = await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
    final allFiles = directory
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.txt'))
        .toList();

    final Map<String, List<File>> groups = {};
    for (final file in allFiles) {
      final date = extractNoteDateTime(file);
      final key = "${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}";
      groups.putIfAbsent(key, () => []).add(file);
    }

    groups.forEach((key, list) {
      list.sort((a, b) => extractNoteDateTime(b).compareTo(extractNoteDateTime(a)));
    });

    final sortedKeys = groups.keys.toList()..sort((a, b) => b.compareTo(a));
    final Map<String, List<File>> sortedGroups = {
      for (final k in sortedKeys) k: groups[k]!,
    };

    if (mounted) {
      setState(() {
        _groupedDays = sortedGroups;
        _isLoading = false;
      });
    }
  }

  Future<void> _toggleSession() async {
    if (_isStarting || _isStopping) return;
    if (_isSessionActive) {
      await _stopSession();
    } else {
      await _startSession();
    }
  }

  Future<void> _startSession() async {
    final micStatus = await Permission.microphone.request();
    if (!micStatus.isGranted) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Permesso microfono necessario per registrare.')),
        );
      }
      return;
    }

    if (await Permission.bluetoothConnect.isDenied) {
      await Permission.bluetoothConnect.request();
    }

    if (!_isServiceEnabled) {
      await _initSpeechEngine();
      if (!_isServiceEnabled) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Motore vocale non pronto sul telefono.')),
          );
        }
        return;
      }
    }

    setState(() {
      _isStarting = true;
      _liveErrorMessage = null;
      _soundLevel = 0.0;
    });

    _pendingPhrase = "";
    _finalizedPhrases.clear();
    _restartTimer?.cancel();
    _watchdogTimer?.cancel();

    // 1. Configura routing audio e attendi la reale apertura del microfono Bluetooth (se connesso e abilitato)
    final routeInfo = await _startBluetoothAudio(useBluetooth: _useBluetoothMic);
    final btActive = routeInfo['active'] == true;
    final btConnected = routeInfo['connected'] == true;
    final btName = (routeInfo['deviceName'] ?? '').toString();

    if (!mounted) return;

    // 2. Crea il file .txt con Data e Ora nel titolo
    final directory = await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
    final now = DateTime.now();
    final datePart = "${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}";
    final timePart = "${now.hour.toString().padLeft(2, '0')}-${now.minute.toString().padLeft(2, '0')}-${now.second.toString().padLeft(2, '0')}";
    _activeFile = File('${directory.path}/Nota_${datePart}_${timePart}.txt');

    await _activeFile!.writeAsString(
      "--- NOTA VOCALE: ${now.toString().split('.')[0]} ---\n\n",
      flush: true,
    );

    setState(() {
      _isStarting = false;
      _isSessionActive = true;
      _isBluetoothAudioActive = btActive;
      _isBluetoothConnected = btConnected;
      _bluetoothDeviceName = btName;
      _sessionSeconds = 0;
    });

    _sessionTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (mounted && _isSessionActive) {
        setState(() => _sessionSeconds++);
      }
    });

    // 3. Suono BEEP sul canale audio gia pronto e attesa di 350ms prima di aprire il microfono vocale
    await _playStartBeep(bluetoothActive: btActive);
    await Future.delayed(const Duration(milliseconds: 350));

    // 4. Avvia ascolto vocale
    if (_isSessionActive && !_isStopping) {
      _startListeningLoop();
    }
  }

  Future<void> _stopSession() async {
    if (_isStopping) return;
    setState(() {
      _isStopping = true;
    });

    _sessionTimer?.cancel();
    _sessionTimer = null;
    _restartTimer?.cancel();
    _watchdogTimer?.cancel();

    // 1. Chiedi al motore vocale di fermare l'acquisizione audio e attendi il risultato finale
    _stopCompleter = Completer<void>();
    await _speech.stop();

    await _stopCompleter!.future.timeout(
      const Duration(milliseconds: 1100),
      onTimeout: () {},
    );
    // Breve margine aggiuntivo per eventuali callback finali in coda
    await Future.delayed(const Duration(milliseconds: 150));

    // 2. Consolida eventuale frase ancora in attesa
    _commitPendingPhrase();

    // 3. Chiudi il canale Bluetooth solo dopo che tutta la trascrizione e' terminata
    await _stopBluetoothAudio();
    _isSessionActive = false;

    bool savedNonEmpty = false;

    // 4. Salva il testo definitivo (o rimuovi il file se non e' stata rilevata alcuna parola)
    if (_activeFile != null && await _activeFile!.exists()) {
      final cleanPhrases = <String>[];
      for (final p in _finalizedPhrases) {
        final t = p.trim();
        if (t.isNotEmpty && (cleanPhrases.isEmpty || cleanPhrases.last != t)) {
          cleanPhrases.add(t);
        }
      }

      if (cleanPhrases.isNotEmpty) {
        final buffer = StringBuffer();
        for (int i = 0; i < cleanPhrases.length; i++) {
          final p = cleanPhrases[i].trim();
          if (p.isEmpty) continue;
          if (buffer.isNotEmpty) {
            final lastChar = buffer.toString().trim().characters.last;
            if (lastChar != '.' && lastChar != '?' && lastChar != '!' && lastChar != ':') {
              buffer.write('. ');
            } else {
              buffer.write(' ');
            }
          }
          buffer.write(p);
        }
        final fullText = buffer.toString().trim();
        final now = DateTime.now();
        final timeStr = "[${formatNoteTime(now)}]";
        await _activeFile!.writeAsString("$timeStr $fullText\n\n", mode: FileMode.append, flush: true);
        await _activeFile!.writeAsString(
          "--- FINE NOTA ---\n",
          mode: FileMode.append,
          flush: true,
        );
        savedNonEmpty = true;
      } else {
        await _activeFile!.delete();
      }
    }

    if (mounted) {
      setState(() {
        _isStopping = false;
        _isSpeechListening = false;
        _isBluetoothAudioActive = false;
        _soundLevel = 0.0;
        _liveErrorMessage = null;
      });
    }

    await _loadFilesFromStorage();
    _refreshBluetoothStatus();

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            savedNonEmpty
                ? 'Nuovo appunto salvato nel giorno di oggi!'
                : 'Nessuna parola rilevata: controlla il microfono e riprova.',
          ),
          backgroundColor: savedNonEmpty ? null : const Color(0xFFD97706),
        ),
      );
    }
  }

  void _startListeningLoop() {
    if (!_isSessionActive || _isStopping || _speech.isListening) return;

    _speech.listen(
      localeId: 'it_IT',
      listenFor: const Duration(hours: 2),
      pauseFor: const Duration(seconds: 10),
      listenOptions: stt.SpeechListenOptions(
        listenMode: stt.ListenMode.dictation,
        partialResults: true,
        cancelOnError: false,
      ),
      onSoundLevelChange: (level) {
        if (!mounted || !_isSessionActive) return;
        final normalized = ((level + 2.0) / 12.0).clamp(0.0, 1.0);
        if ((normalized - _soundLevel).abs() > 0.04) {
          setState(() => _soundLevel = normalized);
        }
      },
      onResult: (result) {
        if (!mounted) return;
        final words = result.recognizedWords.trim();
        if (words.isNotEmpty) {
          setState(() {
            _liveErrorMessage = null;
            if (result.finalResult) {
              _pendingPhrase = words;
            } else if (_pendingPhrase.isEmpty ||
                words.length >= _pendingPhrase.length ||
                !_pendingPhrase.startsWith(words)) {
              _pendingPhrase = words;
            }
          });
        }

        if (result.finalResult) {
          _commitPendingPhrase();
          if (_isStopping && _stopCompleter != null && !_stopCompleter!.isCompleted) {
            _stopCompleter!.complete();
          }
        }
      },
    );
  }

  String _formatDuration(int seconds) {
    final m = (seconds % 3600) ~/ 60;
    final s = seconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String _formatDayLabel(String dateKey) {
    final parts = dateKey.split('-');
    if (parts.length != 3) return dateKey;

    final year = int.parse(parts[0]);
    final month = int.parse(parts[1]);
    final day = int.parse(parts[2]);
    final date = DateTime(year, month, day);

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final diff = today.difference(date).inDays;

    const months = [
      '', 'Gennaio', 'Febbraio', 'Marzo', 'Aprile', 'Maggio', 'Giugno',
      'Luglio', 'Agosto', 'Settembre', 'Ottobre', 'Novembre', 'Dicembre'
    ];
    const weekdays = [
      '', 'Lunedì', 'Martedì', 'Mercoledì', 'Giovedì', 'Venerdì', 'Sabato', 'Domenica'
    ];

    if (diff == 0) {
      return "Oggi, $day ${months[month]}";
    } else if (diff == 1) {
      return "Ieri, $day ${months[month]}";
    } else {
      return "${weekdays[date.weekday]} $day ${months[month]} $year";
    }
  }

  int _calculateDaySize(List<File> files) {
    int total = 0;
    for (final f in files) {
      if (f.existsSync()) total += f.lengthSync();
    }
    return total;
  }

  @override
  Widget build(BuildContext context) {
    final isBusy = _isStarting || _isStopping;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Appunti a Voce'),
        actions: [
          if (!_isSessionActive && !_isStarting)
            IconButton(
              icon: Icon(
                _isBluetoothConnected
                    ? (_useBluetoothMic ? Icons.bluetooth_audio_rounded : Icons.phone_android_rounded)
                    : Icons.bluetooth_disabled_rounded,
                color: _isBluetoothConnected
                    ? (_useBluetoothMic ? const Color(0xFF0284C7) : Colors.grey.shade700)
                    : Colors.grey.shade400,
              ),
              tooltip: _isBluetoothConnected
                  ? (_useBluetoothMic
                      ? 'Microfono Bluetooth attivo (tocca per usare telefono)'
                      : 'Microfono telefono forzato (tocca per usare Bluetooth)')
                  : 'Nessun auricolare Bluetooth rilevato',
              onPressed: () {
                _refreshBluetoothStatus();
                if (_isBluetoothConnected) {
                  setState(() => _useBluetoothMic = !_useBluetoothMic);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        _useBluetoothMic
                            ? 'Microfono Bluetooth riattivato per la prossima registrazione.'
                            : 'Microfono del telefono selezionato (consigliato in ambienti rumorosi).',
                      ),
                      duration: const Duration(seconds: 2),
                    ),
                  );
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Nessun auricolare Bluetooth connesso al momento.'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                }
              },
            ),
        ],
      ),
      body: SafeArea(
        child: _isLoading
            ? const Center(child: CircularProgressIndicator())
            : _groupedDays.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32.0),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.all(20),
                            decoration: const BoxDecoration(
                              color: Color(0xFFE0F2F1),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.mic, size: 48, color: Color(0xFF00796B)),
                          ),
                          const SizedBox(height: 20),
                          const Text(
                            'Nessun appunto registrato',
                            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            'Premi il pulsante in basso per iniziare. Al segnale acustico puoi iniziare a parlare.',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 14, color: Colors.grey.shade600, height: 1.4),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
                    itemCount: _groupedDays.keys.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 12),
                    itemBuilder: (context, index) {
                      final dayKey = _groupedDays.keys.elementAt(index);
                      final dayFiles = _groupedDays[dayKey]!;
                      final dayTitle = _formatDayLabel(dayKey);
                      final totalSize = _calculateDaySize(dayFiles);

                      return InkWell(
                        onTap: () async {
                          await Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => DayDetailScreen(
                                dayKey: dayKey,
                                dayTitle: dayTitle,
                                initialFiles: dayFiles,
                              ),
                            ),
                          );
                          _loadFilesFromStorage();
                        },
                        borderRadius: BorderRadius.circular(18),
                        child: Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: Colors.grey.shade200),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withOpacity(0.02),
                                blurRadius: 10,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 50,
                                height: 50,
                                decoration: BoxDecoration(
                                  color: const Color(0xFFE0F2F1),
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                child: const Icon(Icons.calendar_today_rounded, color: Color(0xFF00796B), size: 24),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      dayTitle,
                                      style: const TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color: Color(0xFF0F172A),
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Row(
                                      children: [
                                        Text(
                                          '${dayFiles.length} ${dayFiles.length == 1 ? "appunto" : "appunti"}',
                                          style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: Color(0xFF00796B),
                                          ),
                                        ),
                                        Text(
                                          ' • ${formatFileBytes(totalSize)}',
                                          style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              Icon(Icons.chevron_right_rounded, color: Colors.grey.shade400, size: 28),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
      ),

      bottomNavigationBar: SafeArea(
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          decoration: BoxDecoration(
            color: Colors.white,
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.06),
                blurRadius: 16,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Indicatore microfono attivo prima o durante la registrazione
              if (_isBluetoothConnected && !_isSessionActive && !_isStarting)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: InkWell(
                    onTap: () => setState(() => _useBluetoothMic = !_useBluetoothMic),
                    borderRadius: BorderRadius.circular(20),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: _useBluetoothMic ? const Color(0xFFE0F2FE) : const Color(0xFFF1F5F9),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: _useBluetoothMic ? const Color(0xFF38BDF8) : const Color(0xFFCBD5E1),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _useBluetoothMic ? Icons.headset_mic_rounded : Icons.smartphone_rounded,
                            size: 16,
                            color: _useBluetoothMic ? const Color(0xFF0284C7) : const Color(0xFF475569),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              _useBluetoothMic
                                  ? 'Mic Bluetooth: ${_bluetoothDeviceName.isNotEmpty ? _bluetoothDeviceName : "Connesso"} (tocca per cambiare)'
                                  : 'Mic Telefono forzato (tocca per usare Bluetooth)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: _useBluetoothMic ? const Color(0xFF0369A1) : const Color(0xFF334155),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

              if (_isSessionActive) ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFCBD5E1)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(
                            _isBluetoothAudioActive
                                ? Icons.headset_mic_rounded
                                : (_isSpeechListening ? Icons.mic : Icons.mic_none),
                            size: 19,
                            color: _isBluetoothAudioActive
                                ? const Color(0xFF0284C7)
                                : (_isSpeechListening ? const Color(0xFF00796B) : Colors.grey),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _isStopping
                                  ? 'Completamento trascrizione finale...'
                                  : (_liveErrorMessage != null
                                      ? _liveErrorMessage!
                                      : (_pendingPhrase.isNotEmpty
                                          ? _pendingPhrase
                                          : (_finalizedPhrases.isNotEmpty
                                              ? _finalizedPhrases.last
                                              : (_isBluetoothAudioActive
                                                  ? 'Mic Bluetooth attivo... parla pure.'
                                                  : 'In ascolto... parla pure.')))),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontStyle: _pendingPhrase.isEmpty && _finalizedPhrases.isEmpty
                                    ? FontStyle.italic
                                    : FontStyle.normal,
                                color: _liveErrorMessage != null
                                    ? const Color(0xFFB45309)
                                    : const Color(0xFF1E293B),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: _isStopping ? 0.0 : _soundLevel,
                          minHeight: 4,
                          backgroundColor: const Color(0xFFE2E8F0),
                          valueColor: AlwaysStoppedAnimation<Color>(
                            _isBluetoothAudioActive ? const Color(0xFF0284C7) : const Color(0xFF00796B),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      AnimatedBuilder(
                        animation: _pulseController,
                        builder: (context, child) {
                          return Container(
                            width: 10,
                            height: 10,
                            margin: const EdgeInsets.only(right: 8),
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.red.withOpacity(_pulseController.value * 0.7 + 0.3),
                            ),
                          );
                        },
                      ),
                      Text(
                        _isStopping
                            ? 'ELABORAZIONE FINALE IN CORSO...'
                            : '${_isBluetoothAudioActive ? "BT • " : ""}${_formatDuration(_sessionSeconds)} ($_currentWordCount parole)',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: _isStopping ? const Color(0xFFD97706) : const Color(0xFFC62828),
                          letterSpacing: 0.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              SizedBox(
                width: double.infinity,
                height: 54,
                child: ElevatedButton.icon(
                  onPressed: isBusy ? null : _toggleSession,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _isSessionActive ? const Color(0xFFC62828) : const Color(0xFF00796B),
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: Colors.grey.shade400,
                    disabledForegroundColor: Colors.white,
                    elevation: 0,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  icon: isBusy
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : Icon(_isSessionActive ? Icons.stop_rounded : Icons.mic_rounded, size: 24),
                  label: Text(
                    _isStarting
                        ? 'Preparazione microfono...'
                        : (_isStopping
                            ? 'Salvataggio in corso...'
                            : (_isSessionActive ? 'Arresta e Salva in Oggi' : 'Avvia Nuova Registrazione')),
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ===================================================================
// 2. PAGINA DEL GIORNO: ANTEPRIMA DIRETTA ED ESPORTAZIONE UNIFICATA
// ===================================================================
class DayDetailScreen extends StatefulWidget {
  final String dayKey;
  final String dayTitle;
  final List<File> initialFiles;

  const DayDetailScreen({
    super.key,
    required this.dayKey,
    required this.dayTitle,
    required this.initialFiles,
  });

  @override
  State<DayDetailScreen> createState() => _DayDetailScreenState();
}

class _DayDetailScreenState extends State<DayDetailScreen> {
  late List<File> _files;
  final Set<File> _selectedFiles = {};
  final Map<String, String> _fileContents = {};
  final Set<String> _expandedFiles = {};
  bool _isLoadingContent = true;

  @override
  void initState() {
    super.initState();
    _files = List.from(widget.initialFiles);
    _loadFileContents();
  }

  Future<void> _loadFileContents() async {
    for (final file in _files) {
      if (await file.exists()) {
        try {
          final text = await file.readAsString();
          _fileContents[file.path] = stripNoteWrapper(text);
        } catch (_) {
          _fileContents[file.path] = "Impossibile leggere il file.";
        }
      }
    }
    if (mounted) {
      setState(() {
        _isLoadingContent = false;
      });
    }
  }

  void _toggleSelection(File file) {
    setState(() {
      if (_selectedFiles.contains(file)) {
        _selectedFiles.remove(file);
      } else {
        _selectedFiles.add(file);
      }
    });
  }

  void _selectAll() {
    setState(() {
      if (_selectedFiles.length == _files.length) {
        _selectedFiles.clear();
      } else {
        _selectedFiles.clear();
        _selectedFiles.addAll(_files);
      }
    });
  }

  // Modifica manuale di un appunto (utile per correggere rapidamente singole parole)
  Future<void> _editSingleFile(File file) async {
    final currentContent = _fileContents[file.path] ?? "";
    final timeMatch = RegExp(r'^(\[\d{2}:\d{2}:\d{2}\])\s*(.*)$', dotAll: true).firstMatch(currentContent);
    final timePrefix = timeMatch?.group(1) ?? "[${formatNoteTime(extractNoteDateTime(file))}]";
    final initialBody = timeMatch != null ? timeMatch.group(2)!.trim() : currentContent;

    final controller = TextEditingController(text: initialBody);

    final updatedBody = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Modifica Appunto'),
        content: TextField(
          controller: controller,
          maxLines: 8,
          minLines: 4,
          autofocus: true,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            hintText: 'Scrivi o correggi il testo...',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annulla')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF00796B)),
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Salva'),
          ),
        ],
      ),
    );
    controller.dispose();

    if (updatedBody != null && updatedBody.isNotEmpty) {
      final dateStr = extractNoteDateTime(file).toString().split('.')[0];
      final newEntry = "$timePrefix $updatedBody";
      await file.writeAsString(
        "--- NOTA VOCALE: $dateStr ---\n\n$newEntry\n\n--- FINE NOTA ---\n",
        flush: true,
      );
      if (mounted) {
        setState(() {
          _fileContents[file.path] = newEntry;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Testo aggiornato e salvato!')),
        );
      }
    }
  }

  // --- ESPORTAZIONE FILE UNIFICATO CRONOLOGICO (.TXT) ---
  Future<File> _generateUnifiedTxtFile(List<File> targetFiles) async {
    final sorted = List<File>.from(targetFiles)
      ..sort((a, b) => extractNoteDateTime(a).compareTo(extractNoteDateTime(b)));

    final List<String> entries = [];

    for (final file in sorted) {
      if (await file.exists()) {
        final raw = await file.readAsString();
        final clean = stripNoteWrapper(raw);

        if (clean.isNotEmpty) {
          final timeStr = formatNoteTime(extractNoteDateTime(file));
          if (!clean.startsWith('[')) {
            entries.add('[$timeStr] $clean');
          } else {
            entries.add(clean);
          }
        }
      }
    }

    final unifiedText = entries.join('\n\n');
    final tempDir = await getTemporaryDirectory();
    final fileName = "Appunti_${widget.dayKey}.txt";
    final unifiedFile = File('${tempDir.path}/$fileName');
    await unifiedFile.writeAsString(unifiedText, flush: true);
    return unifiedFile;
  }

  void _showExportOptionsModal(List<File> targetFiles, String label) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(color: const Color(0xFFE0F2F1), borderRadius: BorderRadius.circular(12)),
                    child: const Icon(Icons.file_upload_outlined, color: Color(0xFF00796B), size: 24),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Esporta $label', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                        Text('${targetFiles.length} ${targetFiles.length == 1 ? "appunto vocale" : "appunti vocali"}', style: TextStyle(fontSize: 12, color: Colors.grey.shade600)),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),

              _buildExportTile(
                icon: Icons.text_snippet_outlined,
                iconColor: const Color(0xFF00796B),
                title: 'Unifica in un unico file .TXT',
                subtitle: 'Crea un solo file con orari e messaggi in ordine cronologico',
                onTap: () async {
                  Navigator.pop(ctx);
                  final unifiedFile = await _generateUnifiedTxtFile(targetFiles);
                  Share.shareXFiles(
                    [XFile(unifiedFile.path)],
                    subject: 'Appunti unificati ${widget.dayTitle}',
                    text: 'In allegato il riepilogo cronologico degli appunti di ${widget.dayTitle}.',
                  );
                },
              ),

              const SizedBox(height: 10),

              _buildExportTile(
                icon: Icons.picture_as_pdf_outlined,
                iconColor: Colors.red.shade700,
                title: 'Esporta come unico PDF',
                subtitle: 'Tutte le note del giorno impaginate in un singolo documento PDF',
                onTap: () async {
                  Navigator.pop(ctx);
                  await _exportUnifiedPdf(targetFiles);
                },
              ),

              const SizedBox(height: 10),

              _buildExportTile(
                icon: Icons.folder_copy_outlined,
                iconColor: Colors.blue.shade700,
                title: 'Invia come file singoli separati',
                subtitle: 'Allega ciascuna registrazione come file .txt autonomo',
                onTap: () {
                  Navigator.pop(ctx);
                  final xFiles = targetFiles.map((f) => XFile(f.path)).toList();
                  Share.shareXFiles(
                    xFiles,
                    subject: '${widget.dayTitle} (${targetFiles.length} file .txt)',
                    text: 'In allegato le note vocali di ${widget.dayTitle}.',
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildExportTile({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          border: Border.all(color: Colors.grey.shade200),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: iconColor.withOpacity(0.12), borderRadius: BorderRadius.circular(10)),
              child: Icon(icon, color: iconColor, size: 24),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0F172A))),
                  const SizedBox(height: 2),
                  Text(subtitle, style: TextStyle(fontSize: 12, color: Colors.grey.shade600)),
                ],
              ),
            ),
            const Icon(Icons.chevron_right, color: Colors.grey),
          ],
        ),
      ),
    );
  }

  // Genera ed esporta PDF unificato cronologico (con sanitizzazione font Helvetica)
  Future<void> _exportUnifiedPdf(List<File> targetFiles) async {
    final sorted = List<File>.from(targetFiles)
      ..sort((a, b) => extractNoteDateTime(a).compareTo(extractNoteDateTime(b)));

    final pdf = pw.Document();
    final List<pw.Widget> widgets = [];

    widgets.add(pw.Header(
      level: 0,
      child: pw.Text(sanitizeForPdf("Riepilogo Appunti - ${widget.dayTitle}"), style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold)),
    ));
    widgets.add(pw.Text("Totale appunti: ${sorted.length}", style: const pw.TextStyle(fontSize: 10, color: PdfColors.grey700)));
    widgets.add(pw.Divider());
    widgets.add(pw.SizedBox(height: 8));

    for (final f in sorted) {
      final timeStr = formatNoteTime(extractNoteDateTime(f));
      final rawText = _fileContents[f.path] ?? stripNoteWrapper(await f.readAsString());
      final text = sanitizeForPdf(rawText);
      widgets.add(
        pw.Container(
          margin: const pw.EdgeInsets.only(bottom: 12),
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Text("[$timeStr]", style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 12, color: PdfColors.teal)),
              pw.SizedBox(height: 2),
              pw.Text(text, style: const pw.TextStyle(fontSize: 12, lineSpacing: 2)),
            ],
          ),
        ),
      );
    }

    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(32),
        build: (pw.Context context) => widgets,
      ),
    );

    final tempDir = await getTemporaryDirectory();
    final pdfFile = File('${tempDir.path}/Appunti_${widget.dayKey}.pdf');
    await pdfFile.writeAsBytes(await pdf.save());

    Share.shareXFiles([XFile(pdfFile.path)], subject: 'Appunti PDF ${widget.dayTitle}');
  }

  Future<void> _deleteSelectedFiles() async {
    final count = _selectedFiles.length;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Elimina Note Selezionate'),
        content: Text('Sei sicuro di voler eliminare definitivamente $count file .txt da questa giornata?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Annulla')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFE53935)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Elimina'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      for (final file in _selectedFiles) {
        if (await file.exists()) {
          await file.delete();
        }
        _files.remove(file);
      }
      _selectedFiles.clear();
      setState(() {});

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$count file eliminati definitivamente.')),
        );
      }
    }
  }

  void _sendSingleWhatsApp(File file) {
    Share.shareXFiles(
      [XFile(file.path)],
      text: 'Nota vocale del ${widget.dayTitle}',
    );
  }

  void _sendSingleEmail(File file) {
    final timeStr = formatNoteTime(extractNoteDateTime(file));
    Share.shareXFiles(
      [XFile(file.path)],
      subject: 'Appunto Vocale ore $timeStr - ${widget.dayTitle}',
      text: 'In allegato il file di testo .txt della registrazione.',
    );
  }

  Future<void> _deleteSingleFile(File file) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Elimina File'),
        content: const Text('Vuoi cancellare definitivamente questo appunto vocale dal telefono?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Annulla')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFE53935)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Elimina'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      if (await file.exists()) {
        await file.delete();
      }
      setState(() {
        _files.remove(file);
        _selectedFiles.remove(file);
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Appunto eliminato.')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final allSelected = _files.isNotEmpty && _selectedFiles.length == _files.length;
    final hasSelection = _selectedFiles.isNotEmpty;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          children: [
            Text(widget.dayTitle, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
            Text(
              '${_files.length} ${_files.length == 1 ? "file salvato" : "file salvati"}',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600, fontWeight: FontWeight.normal),
            ),
          ],
        ),
        actions: [
          if (_files.isNotEmpty)
            TextButton.icon(
              onPressed: _selectAll,
              icon: Icon(allSelected ? Icons.deselect : Icons.select_all, size: 18, color: const Color(0xFF00796B)),
              label: Text(
                allSelected ? 'Deseleziona' : 'Seleziona tutti',
                style: const TextStyle(color: Color(0xFF00796B), fontWeight: FontWeight.bold, fontSize: 13),
              ),
            ),
        ],
      ),
      body: SafeArea(
        child: _isLoadingContent
            ? const Center(child: CircularProgressIndicator())
            : _files.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32.0),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.folder_open, size: 48, color: Colors.grey.shade300),
                          const SizedBox(height: 12),
                          const Text(
                            'Tutti gli appunti di questa giornata sono stati eliminati.',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 14, color: Colors.grey),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 100),
                    itemCount: _files.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 14),
                    itemBuilder: (context, index) {
                      final file = _files[index];
                      final isSelected = _selectedFiles.contains(file);
                      final noteTime = extractNoteDateTime(file);
                      final timeStr = formatNoteTime(noteTime);
                      final sizeStr = formatFileBytes(file.existsSync() ? file.lengthSync() : 0);
                      final content = _fileContents[file.path] ?? "";
                      final isExpanded = _expandedFiles.contains(file.path);
                      final isLong = content.length > 220;

                      return Container(
                        decoration: BoxDecoration(
                          color: isSelected ? const Color(0xFFE0F2F1) : Colors.white,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: isSelected ? const Color(0xFF00796B) : Colors.grey.shade200,
                            width: isSelected ? 2.0 : 1.0,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(0.02),
                              blurRadius: 8,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
                              child: Row(
                                children: [
                                  Checkbox(
                                    value: isSelected,
                                    activeColor: const Color(0xFF00796B),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
                                    onChanged: (_) => _toggleSelection(file),
                                  ),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Ore $timeStr',
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 14,
                                            color: isSelected ? const Color(0xFF004D40) : const Color(0xFF0F172A),
                                          ),
                                        ),
                                        Text(
                                          '${file.uri.pathSegments.last} • $sizeStr',
                                          style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
                                        ),
                                      ],
                                    ),
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.chat_bubble_outline, color: Color(0xFF25D366), size: 20),
                                    tooltip: 'Invia questa nota su WhatsApp',
                                    onPressed: () => _sendSingleWhatsApp(file),
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.email_outlined, color: Color(0xFF1976D2), size: 20),
                                    tooltip: 'Invia questa nota via Email',
                                    onPressed: () => _sendSingleEmail(file),
                                  ),
                                  PopupMenuButton<String>(
                                    icon: const Icon(Icons.more_vert, size: 20, color: Colors.grey),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                                    onSelected: (val) {
                                      if (val == 'edit') _editSingleFile(file);
                                      if (val == 'copy') {
                                        Clipboard.setData(ClipboardData(text: content));
                                        ScaffoldMessenger.of(context).showSnackBar(
                                          const SnackBar(content: Text('Testo copiato negli appunti!')),
                                        );
                                      }
                                      if (val == 'delete') _deleteSingleFile(file);
                                    },
                                    itemBuilder: (ctx) => [
                                      const PopupMenuItem(
                                        value: 'edit',
                                        child: Row(
                                          children: [
                                            Icon(Icons.edit_outlined, size: 18, color: Color(0xFF00796B)),
                                            SizedBox(width: 10),
                                            Text('Modifica testo'),
                                          ],
                                        ),
                                      ),
                                      const PopupMenuItem(
                                        value: 'copy',
                                        child: Row(
                                          children: [
                                            Icon(Icons.copy, size: 18),
                                            SizedBox(width: 10),
                                            Text('Copia testo'),
                                          ],
                                        ),
                                      ),
                                      const PopupMenuItem(
                                        value: 'delete',
                                        child: Row(
                                          children: [
                                            Icon(Icons.delete_outline, color: Colors.red, size: 18),
                                            SizedBox(width: 10),
                                            Text('Elimina file .txt', style: TextStyle(color: Colors.red)),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),

                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                              child: Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: isSelected ? Colors.white.withOpacity(0.8) : const Color(0xFFF1F5F9),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    SelectableText(
                                      content.isEmpty
                                          ? "Nota vuota o senza testo."
                                          : (isLong && !isExpanded ? "${content.substring(0, 220)}..." : content),
                                      style: const TextStyle(
                                        fontSize: 14.5,
                                        height: 1.45,
                                        color: Color(0xFF1E293B),
                                      ),
                                    ),
                                    if (isLong)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 6),
                                        child: GestureDetector(
                                          onTap: () {
                                            setState(() {
                                              if (isExpanded) {
                                                _expandedFiles.remove(file.path);
                                              } else {
                                                _expandedFiles.add(file.path);
                                              }
                                            });
                                          },
                                          child: Text(
                                            isExpanded ? 'Riduci testo' : 'Leggi tutto...',
                                            style: const TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.bold,
                                              color: Color(0xFF00796B),
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
      ),

      bottomNavigationBar: _files.isEmpty
          ? null
          : SafeArea(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.08),
                      blurRadius: 16,
                      offset: const Offset(0, -4),
                    ),
                  ],
                ),
                child: hasSelection
                    ? Row(
                        children: [
                          OutlinedButton.icon(
                            onPressed: _deleteSelectedFiles,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: const Color(0xFFE53935),
                              side: const BorderSide(color: Color(0xFFE53935), width: 1.5),
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                            ),
                            icon: const Icon(Icons.delete_outline, size: 20),
                            label: Text('Elimina (${_selectedFiles.length})'),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: () => _showExportOptionsModal(
                                _selectedFiles.toList(),
                                "${_selectedFiles.length} note selezionate",
                              ),
                              style: FilledButton.styleFrom(
                                backgroundColor: const Color(0xFF00796B),
                                padding: const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                              ),
                              icon: const Icon(Icons.share_outlined, size: 20),
                              label: Text(
                                'Invia ${_selectedFiles.length} Selezionati',
                                style: const TextStyle(fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ],
                      )
                    : SizedBox(
                        width: double.infinity,
                        height: 52,
                        child: FilledButton.icon(
                          onPressed: () => _showExportOptionsModal(
                            _files,
                            "tutte le note del giorno",
                          ),
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xFF00796B),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          ),
                          icon: const Icon(Icons.share, size: 20),
                          label: Text(
                            'Esporta Note del Giorno (${_files.length})',
                            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                          ),
                        ),
                      ),
              ),
            ),
    );
  }
}
