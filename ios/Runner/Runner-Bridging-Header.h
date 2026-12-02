// Swift 端只需插件注册头。
// 不再 #import "AppDelegate.h"：AppDelegate 由 Swift 实现并用 @objc(AppDelegate)
// 显式导出 OC 符号，若此处再声明同名 OC 类会造成 Swift/ObjC 类名冲突。
#import "GeneratedPluginRegistrant.h"
