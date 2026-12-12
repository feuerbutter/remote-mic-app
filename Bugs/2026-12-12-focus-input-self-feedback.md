# 聚焦当前应用时误报失败

无线麦 SayAll 自身位于前台时，输入框聚焦器会跳过自身以避免辅助功能调用死锁。旧的动作反馈把同一结果解释为执行失败，重试时再次弹出提示。

现在在目标判定处单独识别主动跳过。其他窗口、无前台应用和权限拒绝继续保留原有失败反馈。测试先初始化 AppKit，确保当前进程有可用的进程标识，再分别检查跳过和失败路径。

运行 `swift test --disable-keychain --filter ActionFeedbackCenterTests`，并按[聚焦手册](../Testing/CustomApplicationFocus.md)核对真实窗口。
