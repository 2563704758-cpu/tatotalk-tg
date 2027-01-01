#import <Foundation/Foundation.h>

#import "krw.h"
#import "duo_worker_io.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT BOOL krw_duo_remotecall_milestone_is_supported(void);

// A failed worker request must not fall back to controller-local kernel I/O.
FOUNDATION_EXPORT BOOL krw_duo_attach_worker_io(
    RCDuoWorkerIO *io, NSError **error);
FOUNDATION_EXPORT void krw_duo_detach_worker_io(void);
FOUNDATION_EXPORT BOOL krw_duo_worker_io_quarantined(void);

FOUNDATION_EXPORT BOOL krw_duo_remote_call(
    void (^ _Nullable progress)(NSInteger stage),
    krw_log_block_t _Nullable logger,
    NSError **error);

// Runs only the cross-process getpid call and restores the target. It does
// not create the visual overlay. `remotePID` receives SpringBoard's PID.
FOUNDATION_EXPORT BOOL krw_duo_getpid(
    pid_t *remotePID,
    krw_log_block_t _Nullable logger,
    NSError **error);

// TatoTalk: extra SpringBoard action executed inside the same overlay remote
// call. action 0 = none, 1 = open app (arg = bundle id).
FOUNDATION_EXPORT void krw_duo_set_extra_action(int action, const char * _Nullable argument);

// TatoTalk 常驻监听：krw_duo_getpid 在设置 mode=1 后不立即 restore，而是把
// SpringBoard 目标线程挂在自己的异常端口上，阻塞等待下面 post 进来的命令：
//   open  (arg=bundle id)  /  shot (arg=输出路径)  /  hide (arg=类名)  /  ping  /  stop
// 退出（stop、出错或 App 被杀）后走原 restore + cleanup。
FOUNDATION_EXPORT void krw_duo_listen_set_mode(int enabled);
FOUNDATION_EXPORT int krw_duo_listen_post(const char *command, const char * _Nullable argument);
FOUNDATION_EXPORT void krw_duo_listen_request_stop(void);
FOUNDATION_EXPORT int krw_duo_listen_is_active(void);

NS_ASSUME_NONNULL_END
