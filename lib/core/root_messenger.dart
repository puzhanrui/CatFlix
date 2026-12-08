import 'package:flutter/material.dart';

/// 全局根 ScaffoldMessenger 的 key（R41）。
///
/// MaterialApp 配上它之后，详情页等页面在 dispose 时能把残留的
/// SnackBar 收掉——视频实证：播放失败的报错条跟随页面返回、盖在搜索页
/// 底部一直不消失。配 key 不改动原有 ScaffoldMessenger.of 的解析
/// 行为，只多一个编程式入口。
final GlobalKey<ScaffoldMessengerState> rootMessengerKey =
    GlobalKey<ScaffoldMessengerState>();
