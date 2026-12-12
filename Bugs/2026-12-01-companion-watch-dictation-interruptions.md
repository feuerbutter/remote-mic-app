# Watch 听写提前结束

旧中继在每个音频包上重新建立到 Mac 的 TLS 连接。慢回复会积压音频，超过原来的队列容量后会取消录音。手表进入后台也会主动结束采集。

整合版在一段语音中复用一次认证连接。手表在用户启动的音频会话中继续录音，按顺序合并积压的音频。正常停止时先发送尾包，再在 Mac 上排空播放队列。错误和超时单独记录。手机后台转发和手表应答丢失的处理见[中继修复](2026-12-12-watch-relay-timeout.md)。

运行 `swift test --disable-keychain --package-path CompanionControl` 验证本机 TLS 连接复用和慢回复时的采样顺序。按[真机手册](../Testing/CompanionControl.md)检查垂腕、锁屏和最终文字。
