// extras/shell-caller.sh 的退出码约定（与脚本头部注释保持一致）：
//   0 = 执行完成，3 = 用户在提权侧确认框里主动取消，其它 = 失败
export const SHELL_CALLER_EXIT_CANCELLED = 3;

/**
 * 把卸载退出码翻译成界面提示。
 *
 * 单独识别 3（取消）：此时包管理器一步都没执行，交给用户当「失败」看会误导排查
 * 方向（以为包管理器/权限出错）。其它非 0 退出码仍按失败处理。
 */
export const describeRemoveExitCode = (code: number | null): string => {
  if (code === 0) return "卸载完成";
  if (code === null) return "卸载被中断（进程未返回退出码）";
  if (code === SHELL_CALLER_EXIT_CANCELLED) return "已取消卸载";
  return `卸载失败，退出码 ${code}`;
};
