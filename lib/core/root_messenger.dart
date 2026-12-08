import 'package:flutter/material.dart';

/// 全局根 ScaffoldMessenger 的 key（R41）。
///
/// MaterialApp 配上它之后，详情页等页面在 dispose 时能把残留的
/// 提示药丸收掉（经 lib/core/app_toast.dart 的 hideAppToast）——
/// 视频实证：播放失败的报错条跟随页面返回、盖在搜索页底部一直
/// 不消失。配 key 不改动 ScaffoldMessenger.of 的解析行为，
/// 只多一个编程式入口。
final GlobalKey<ScaffoldMessengerState> rootMessengerKey =
    GlobalKey<ScaffoldMessengerState>();
