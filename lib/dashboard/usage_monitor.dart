import 'dart:async';
import 'dart:typed_data';
import 'dart:convert';
import 'package:installed_apps/app_info.dart';
import 'package:installed_apps/installed_apps.dart';
import 'package:flutter/material.dart';
import 'package:usage_stats_new/usage_stats.dart';
import 'package:shared_preferences/shared_preferences.dart';

const Map<int, String> eventTypeMap = {
  1: "Activity Resumed",
  23: "Activity Stopped",
  2: "Activity Paused",
};

const List<String> eventTypeForDurationList = [
  "Activity Resumed",
  "Activity Paused",
  "Activity Stopped",
];

const List<String> appNameExcludedList = [
  "Permission controller",
  "Pixel Launcher",
  "Quickstep",
  "System UI",
];

class AppEvent {
  AppEvent({
    required this.time,
    required this.appName,
    required this.appIconByte,
    required this.eventType,
  });

  DateTime time;
  String appName;
  Uint8List? appIconByte;
  String? eventType;
}

class AppUsage {
  AppUsage({
    required this.appName,
    required this.appIconByte,
    required this.time,
    required this.durationInSeconds,
  });

  String appName;
  Uint8List? appIconByte;
  DateTime time;
  int durationInSeconds;

  // Add serialization methods for caching
  Map<String, dynamic> toJson() {
    return {
      'appName': appName,
      'appIconByte': appIconByte != null ? base64Encode(appIconByte!) : null,
      'time': time.millisecondsSinceEpoch,
      'durationInSeconds': durationInSeconds,
    };
  }

  factory AppUsage.fromJson(Map<String, dynamic> json) {
    return AppUsage(
      appName: json['appName'] as String,
      appIconByte: json['appIconByte'] != null ? base64Decode(json['appIconByte']) : null,
      time: DateTime.fromMillisecondsSinceEpoch(json['time'] as int),
      durationInSeconds: json['durationInSeconds'] as int,
    );
  }
}

class UsageMonitor with WidgetsBindingObserver {
  Timer? _timer;
  List<AppUsage> _usages = [];
  Function(List<AppUsage>)? _onUpdate;
  final String _currentAppPackage = 'com.nth.lockerapp'; // Update with your actual package
  bool _isActive = false;
  bool _permissionGranted = false;

  // Cache for app info to avoid repeated API calls
  final Map<String, AppInfo> _appInfoCache = {};

  // Singleton pattern
  static final UsageMonitor _instance = UsageMonitor._internal();
  factory UsageMonitor() => _instance;
  UsageMonitor._internal() {
    WidgetsBinding.instance.addObserver(this);
    _initializeMonitor();
  }

  Future<void> _initializeMonitor() async {
    await _loadCachedData();
    await _checkAndRequestPermission();
  }

  Future<void> _loadCachedData() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cachedDataJson = prefs.getString('usage_data');
      if (cachedDataJson != null) {
        final List<dynamic> cachedList = json.decode(cachedDataJson);
        _usages = cachedList.map((item) => AppUsage.fromJson(item)).toList();
        debugPrint('Loaded ${_usages.length} cached usage records');

        // Trigger update with cached data if we have a callback
        _onUpdate?.call(_usages);
      }
    } catch (e) {
      debugPrint('Error loading cached data: $e');
    }
  }

  Future<void> _cacheData() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final usageJson = _usages.map((usage) => usage.toJson()).toList();
      await prefs.setString('usage_data', json.encode(usageJson));
      debugPrint('Cached ${_usages.length} usage records');
    } catch (e) {
      debugPrint('Error caching data: $e');
    }
  }

  Future<bool> _checkAndRequestPermission() async {
    try {
      // Fix: Handle void return type properly
      bool? granted = await UsageStats.checkUsagePermission();
      if (granted != true) {
        // Request permission (this returns void)
        await UsageStats.grantUsagePermission();

        // Check again after requesting
        granted = await UsageStats.checkUsagePermission();
      }

      _permissionGranted = granted == true;
      debugPrint('Usage stats permission granted: $_permissionGranted');
      return _permissionGranted;
    } catch (e) {
      debugPrint('Error checking/requesting permission: $e');
      _permissionGranted = false;
      return false;
    }
  }

  Future<AppInfo?> _getAppInfo(String packageName) async {
    if (packageName == _currentAppPackage) return null;

    // Check cache first
    if (_appInfoCache.containsKey(packageName)) {
      return _appInfoCache[packageName];
    }

    try {
      final appInfo = await InstalledApps.getAppInfo(packageName,null);
      if (appInfo != null) {
        _appInfoCache[packageName] = appInfo;
      }
      return appInfo;
    } catch (e) {
      debugPrint('Error getting app info for $packageName: $e');
      return null;
    }
  }

  Future<void> startMonitoring(Function(List<AppUsage>) onUpdate) async {
    if (_isActive) return;

    _onUpdate = onUpdate;
    _isActive = true;

    // Check permission
    if (!_permissionGranted) {
      bool hasPermission = await _checkAndRequestPermission();
      if (!hasPermission) {
        debugPrint('Usage stats permission not granted');
        return;
      }
    }

    // Send cached data immediately if available
    if (_usages.isNotEmpty) {
      _onUpdate?.call(_usages);
    }

    // Initial update
    await _updateUsageData();

    // Start periodic updates every 30 seconds
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 30), (timer) {
      if (_isActive) {
        _updateUsageData();
      }
    });

    debugPrint('Usage monitoring started');
  }

  void stopMonitoring() {
    _isActive = false;
    _timer?.cancel();
    _timer = null;
    _onUpdate = null;
    debugPrint('Usage monitoring stopped');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    debugPrint('App lifecycle state changed: $state');
    switch (state) {
      case AppLifecycleState.resumed:
        if (_isActive) {
          _updateUsageData();
        }
        break;
      case AppLifecycleState.paused:
        _cacheData();
        break;
      case AppLifecycleState.detached:
        _cacheData();
        break;
      default:
        break;
    }
  }

  Future<void> _updateUsageData() async {
    if (!_isActive || !_permissionGranted) return;

    try {
      DateTime endDate = DateTime.now();
      DateTime startDate = endDate.subtract(const Duration(hours: 1));

      List<EventUsageInfo> queryEvents = await UsageStats.queryEvents(startDate, endDate);
      Map<String, List<AppEvent>> appNameToAppEventMap = {};
      Uint8List defaultIcon = Uint8List(0);

      // Process events to create app events
      for (var event in queryEvents) {
        await _processEventData(event, appNameToAppEventMap, defaultIcon);
      }

      // Convert events to usage data
      List<AppUsage> newUsages = [];
      await _processAppEvents(appNameToAppEventMap, newUsages, defaultIcon);

      if (!_isActive) return;

      // Update usages and notify listeners
      _usages = newUsages;
      _onUpdate?.call(_usages);

      // Cache the data
      await _cacheData();

      debugPrint('Usage data updated: ${_usages.length} apps tracked');
    } catch (e) {
      debugPrint('Error updating usage data: $e');
    }
  }

  Future<void> _processEventData(EventUsageInfo event,
      Map<String, List<AppEvent>> appNameToAppEventMap, Uint8List defaultIcon) async {
    var packageName = event.packageName;
    if (packageName == null || packageName == _currentAppPackage) return;

    var eventType = eventTypeMap[int.parse(event.eventType ?? '0')];
    if (eventType == null || !eventTypeForDurationList.contains(eventType)) return;

    // Get app info
    AppInfo? appInfo = await _getAppInfo(packageName);
    if (appInfo == null) return;

    // Skip excluded apps
    if (appNameExcludedList.contains(appInfo.name)) return;

    var appEvent = AppEvent(
      time: DateTime.fromMillisecondsSinceEpoch(int.parse(event.timeStamp ?? '0')),
      appName: appInfo.name, // Use actual app name instead of package name
      appIconByte: appInfo.icon ?? defaultIcon,
      eventType: eventType,
    );

    appNameToAppEventMap.putIfAbsent(appEvent.appName, () => []).add(appEvent);
  }

  Future<void> _processAppEvents(Map<String, List<AppEvent>> appNameToAppEventMap,
      List<AppUsage> appUsages, Uint8List defaultIcon) async {
    Map<String, int> aggregatedDurations = {};
    Map<String, Uint8List?> appIcons = {};

    appNameToAppEventMap.forEach((appName, events) {
      // Sort events by time
      events.sort((a, b) => a.time.compareTo(b.time));

      for (int x = 0; x < events.length; x++) {
        var eventX = events[x];
        if (eventX.eventType == "Activity Resumed") {
          // Find the next pause/stop event
          int y = x + 1;
          while (y < events.length &&
              !(events[y].eventType == "Activity Paused" ||
                  events[y].eventType == "Activity Stopped")) {
            y++;
          }

          if (y < events.length) {
            var eventY = events[y];
            Duration duration = eventY.time.difference(eventX.time);
            int durationInSeconds = duration.inSeconds;

            // Only count significant usage (more than 1 second)
            if (durationInSeconds > 1) {
              aggregatedDurations[appName] =
                  (aggregatedDurations[appName] ?? 0) + durationInSeconds;
              appIcons[appName] = eventX.appIconByte;
            }
          }
        }
      }
    });

    // Create AppUsage objects
    aggregatedDurations.forEach((appName, duration) {
      appUsages.add(AppUsage(
        appName: appName,
        appIconByte: appIcons[appName] ?? defaultIcon,
        time: DateTime.now(),
        durationInSeconds: duration,
      ));
    });

    // Sort by usage duration (highest first)
    appUsages.sort((a, b) => b.durationInSeconds.compareTo(a.durationInSeconds));
  }

  // Public method to get current usage data
  List<AppUsage> getCurrentUsages() {
    return List.from(_usages);
  }

  // Public method to force refresh
  Future<void> forceRefresh() async {
    if (_isActive) {
      await _updateUsageData();
    }
  }

  @override
  void dispose() {
    stopMonitoring();
    WidgetsBinding.instance.removeObserver(this);
  }
}