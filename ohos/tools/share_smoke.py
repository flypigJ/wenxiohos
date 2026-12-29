"""Check card targets, back navigation and live share replacement in the same process."""
import argparse
import json
import re
import subprocess
import time

BUNDLE = "com.asterlink.app"
# No share ID, network request, account action or persistent history entry.
LINK = "https://pan.quark.cn/s/?test=1"
OTHER = "https://drive.uc.cn/s/?test=2"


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
        if not path or not re.fullmatch(r"/data/local/tmp/[\w/.-]+\.json", path.group()) or ".." in path.group():
            raise RuntimeError("Cannot inspect the UI layout")
        try:
            nodes = [json.loads(shell("cat", path.group()))]
        finally:
            shell("unlink", path.group())
        while nodes:
            node = nodes.pop()
            attrs = node.get("attributes", {})
            if attrs.get("text") == text:
                x, y, right, bottom = map(int, re.findall(r"-?\d+", attrs["bounds"]))
                return str((x + right) // 2), str((y + bottom) // 2)
            nodes.extend(node.get("children", []))
        raise RuntimeError("Expected UI label was not found: " + text)

    def send(link):
        shell("aa", "start", "-b", BUNDLE, "-a", "EntryAbility", "-A", "ohos.want.action.sendData",
              "--ps", "ohos.extra.param.key.text", link)
        time.sleep(1.4)
        find(link)

    send(LINK)
    pid = shell("pidof", BUNDLE).strip()
    if not pid.isdigit():
        raise RuntimeError("Application did not launch")
    # Both the address and the title belong to the tappable card.
    for link, label, title in ((LINK, "pan.quark.cn/s/", "夸克网盘"),
                               (OTHER, "UC网盘", "UC网盘")):
        if link != LINK:
            send(link)
        # The address and title must match the newly received text. Both
        # fixtures have one item, which catches stale by-value builder state.
        address = link.split("://", 1)[1].split("?", 1)[0]
        find(address)
        point = find(label)
        foreground()
        shell("uitest", "uiInput", "click", *point)
        time.sleep(0.7)
        find("重新加载")
        find(title)
        foreground()
        shell("uitest", "uiInput", "keyEvent", "Back")
        time.sleep(0.5)
        find(address)
        if shell("pidof", BUNDLE).strip() != pid:
            raise RuntimeError("The app restarted during navigation")
        print(f"PASS {label}: share page opened and system back returned to results")


if __name__ == "__main__":
    main()
