"""Device regression: open shared text twice and navigate back without restarting the app."""
import argparse
import json
import re
import subprocess
import time

BUNDLE = "com.asterlink.app"
# No share ID, network request, account action or persistent history entry.
LINK = "https://pan.quark.cn/s/?test=1"


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--device", required=True)
    device = args.parse_args().device

    def shell(*cmd):
        output = subprocess.check_output(["hdc", "-t", device, "shell", *cmd], timeout=15)
        return output.decode("utf-8", errors="replace")

    def foreground():
        record = shell("aa", "dump", "-l")
        if not re.search(r"app name \[com\.asterlink\.app\](?:(?!app name).){0,950}state #FOREGROUND",
                         record, re.S):
            raise RuntimeError("Wenxi is not in the foreground")

    def find(text):
        foreground()
        path = re.search(r"/[\w/.-]+\.json", shell("uitest", "dumpLayout"))
        if not path:
            raise RuntimeError("Cannot inspect the UI layout")
        nodes = [json.loads(shell("cat", path.group()))]
        while nodes:
            node = nodes.pop()
            attrs = node.get("attributes", {})
            if attrs.get("text") == text:
                x, y, right, bottom = map(int, re.findall(r"-?\d+", attrs["bounds"]))
                return str((x + right) // 2), str((y + bottom) // 2)
            nodes.extend(node.get("children", []))
        raise RuntimeError("Expected UI label was not found: " + text)

    shell("aa", "start", "-b", BUNDLE, "-a", "EntryAbility", "-A", "ohos.want.action.sendData",
          "--ps", "ohos.extra.param.key.text", LINK)
    time.sleep(1.4)
    pid = shell("pidof", BUNDLE).strip()
    if not pid.isdigit():
        raise RuntimeError("Application did not launch")
    for label in ("pan.quark.cn/s/", "打开"):
        point = find(label)
        foreground()
        shell("uitest", "uiInput", "click", *point)
        time.sleep(0.7)
        find("重新加载")
        foreground()
        shell("uitest", "uiInput", "keyEvent", "Back")
        time.sleep(0.5)
        find("打开")
        if shell("pidof", BUNDLE).strip() != pid:
            raise RuntimeError("The app restarted during navigation")
        print(f"PASS {label}: share page opened and system back returned to results")


if __name__ == "__main__":
    main()
