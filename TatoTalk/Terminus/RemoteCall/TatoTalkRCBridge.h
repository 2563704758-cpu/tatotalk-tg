#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 在当前已就绪的 Terminus 内核会话上解析 RemoteCall 运行布局并探测 SpringBoard。
/// 返回 JSON 字符串（ok / target / springboard_pid / kernel_va_bits / compat_init / error）。
/// 不执行任何 RemoteCall 注入（只解析布局 + 读 pid），不修改 SpringBoard。
FOUNDATION_EXPORT NSString *tato_rc_selftest_json(void);

/// Duo 通道 getpid 自检：需要已就绪的 Terminus 内核会话（krw_is_ready）。
/// 启动 worker IO、attach、在 SpringBoard 里执行 getpid、detach 并关闭。
/// 返回 JSON（ok / connected / attached / remote_pid / error / logs / quarantined）。
FOUNDATION_EXPORT NSString *tato_rc_duo_getpid_json(void);
/// 带进度回调版本：每个阶段回调 stage 字符串（start/resolve_begin/resolve_ok/.../done）
FOUNDATION_EXPORT NSString *tato_rc_duo_getpid_json_progress(void (^ _Nullable progress)(NSString *stage));

/// 设置 Duo overlay 里的额外 SpringBoard 动作（0=无，1=拉起 App，arg=Bundle ID）。
FOUNDATION_EXPORT void tato_rc_duo_set_action(int action, const char * _Nullable argument);

/// 本进程内验证 arm64e 的 IMP 签名约定（key=A, modifier=0）：
/// 1 = 通过，0 = 结果不符，负值 = 环境缺类/方法。只在 App 自己进程里跑。
FOUNDATION_EXPORT int tato_imp_auth_selftest(void);

/// 常驻监听：起一个后台线程，把 SpringBoard 目标线程挂在异常端口上并发一次
/// getpid；之后阻塞等待 post 命令（open/shot/hide/ping/stop）。返回 1 已启动，
/// 0 已在运行，-1 创建线程失败。调用前需 kernel 已就绪（TatoTalkKernel.run）。
FOUNDATION_EXPORT int tato_rc_duo_listen_start(void);
FOUNDATION_EXPORT int tato_rc_duo_listen_post(const char *command, const char * _Nullable argument);
FOUNDATION_EXPORT void tato_rc_duo_listen_stop(void);
FOUNDATION_EXPORT int tato_rc_duo_listen_active(void);

NS_ASSUME_NONNULL_END
