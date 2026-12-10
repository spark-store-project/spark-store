import { describe, expect, it } from "vitest";

import {
  describeRemoveExitCode,
  SHELL_CALLER_EXIT_CANCELLED,
} from "../../../electron/main/backend/remove-result";

describe("describeRemoveExitCode", () => {
  it("退出码 0 显示卸载完成", () => {
    expect(describeRemoveExitCode(0)).toBe("卸载完成");
  });

  it("退出码 3 显示已取消而不是失败", () => {
    expect(SHELL_CALLER_EXIT_CANCELLED).toBe(3);
    expect(describeRemoveExitCode(SHELL_CALLER_EXIT_CANCELLED)).toBe(
      "已取消卸载",
    );
  });

  it("其它非 0 退出码仍按失败提示并带上退出码", () => {
    expect(describeRemoveExitCode(1)).toBe("卸载失败，退出码 1");
    expect(describeRemoveExitCode(100)).toBe("卸载失败，退出码 100");
    expect(describeRemoveExitCode(-1)).toBe("卸载失败，退出码 -1");
  });

  it("没有退出码时提示被中断", () => {
    expect(describeRemoveExitCode(null)).toBe("卸载被中断（进程未返回退出码）");
  });
});
