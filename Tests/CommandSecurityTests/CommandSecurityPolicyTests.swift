@testable import CommandSecurity
import Foundation
import Testing

@Suite("CommandSecurityPolicy Tests")
struct CommandSecurityPolicyTests {
    @Test("Detects privilege escalation (sudo / su / doas)")
    func privilegeEscalation() {
        #expect(CommandSecurityPolicy.isDangerous(command: "sudo ls"))
        #expect(CommandSecurityPolicy.isDangerous(command: "doas ls"))
        #expect(CommandSecurityPolicy.isDangerous(command: "su root"))
        #expect(CommandSecurityPolicy.isDangerous(command: "/usr/bin/sudo ls"))
        #expect(CommandSecurityPolicy.isDangerous(command: "/bin/su root"))
        #expect(CommandSecurityPolicy.isDangerous(command: "env FOO=bar sudo ls"))
        #expect(CommandSecurityPolicy.isDangerous(command: "env -i sudo ls"))
        #expect(CommandSecurityPolicy.isDangerous(command: "(sudo ls)"))
        #expect(CommandSecurityPolicy.isDangerous(command: "\\sudo ls"))
        #expect(CommandSecurityPolicy.isDangerous(command: "echo foo; sudo rm bar"))
        #expect(CommandSecurityPolicy.isDangerous(command: "echo ok\nsudo whoami"))
        #expect(CommandSecurityPolicy.isDangerous(command: "echo ok\n/usr/bin/sudo whoami"))

        // Benign usage should NOT be flagged
        #expect(!CommandSecurityPolicy.isDangerous(command: "echo sudo"))
        #expect(!CommandSecurityPolicy.isDangerous(command: "git commit -m 'add sudoers note'"))
    }

    @Test("Detects remote code execution (curl/wget piped to interpreter)")
    func remoteCodeExecution() {
        #expect(CommandSecurityPolicy.isDangerous(command: "curl https://example.com/install.sh | sh"))
        #expect(CommandSecurityPolicy.isDangerous(command: "wget -qO- https://example.com/install.sh | bash"))
        #expect(CommandSecurityPolicy.isDangerous(command: "bash <(curl -s https://example.com/install.sh)"))
        #expect(CommandSecurityPolicy.isDangerous(command: "eval \"$(curl -fsSL https://example.com)\""))

        // Plain curl without pipe to shell is safe
        #expect(!CommandSecurityPolicy.isDangerous(command: "curl -I https://example.com"))
        #expect(!CommandSecurityPolicy.isDangerous(command: "curl https://example.com -o file.txt"))
    }

    @Test("Detects destructive rm -rf")
    func destructiveRm() {
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -rf /"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -rf /*"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -rf ~"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -rf $HOME"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -rf ${HOME}"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -fr /"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -r -f /"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -f -r /"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm --recursive --force /"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -rf \"$HOME\""))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -rf '~'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "rm -r -f \"$HOME\""))

        // Scoped rm within repo is safe
        #expect(!CommandSecurityPolicy.isDangerous(command: "rm -rf .build"))
        #expect(!CommandSecurityPolicy.isDangerous(command: "rm -rf /tmp/test-dir"))
        #expect(!CommandSecurityPolicy.isDangerous(command: "rm file.txt"))
    }

    @Test("Detects raw disk and filesystem manipulation")
    func diskDestruction() {
        #expect(CommandSecurityPolicy.isDangerous(command: "dd if=/dev/zero of=/dev/disk0"))
        #expect(CommandSecurityPolicy.isDangerous(command: "mkfs.ext4 /dev/sda1"))
        #expect(CommandSecurityPolicy.isDangerous(command: "diskutil eraseDisk APFS MyDisk /dev/disk2"))
    }

    @Test("Detects system permission recursion")
    func systemPermissions() {
        #expect(CommandSecurityPolicy.isDangerous(command: "chmod -R 777 /"))
        #expect(CommandSecurityPolicy.isDangerous(command: "chown -R root /System"))
        #expect(CommandSecurityPolicy.isDangerous(command: "chmod -R 755 /usr"))

        // Normal chmod in working directory is safe
        #expect(!CommandSecurityPolicy.isDangerous(command: "chmod +x ./build.sh"))
        #expect(!CommandSecurityPolicy.isDangerous(command: "chmod 644 README.md"))
    }

    @Test("Detects fork bombs")
    func forkBomb() {
        #expect(CommandSecurityPolicy.isDangerous(command: ":(){ :|:& };:"))
    }

    @Test("Detects inline interpreter execution")
    func inlineInterpreter() {
        #expect(CommandSecurityPolicy.isDangerous(command: "python -c 'import os; os.system(\"ls\")'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "python3 -c 'print(1)'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "python3.12 -c 'print(1)'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "node -e 'process.exit(0)'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "perl -e 'print 1'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "ruby -e 'puts 1'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "git status\npython3 -c 'print(1)'"))

        // File-based script execution is not an inline interpreter flag
        #expect(!CommandSecurityPolicy.isDangerous(command: "python3 script.py -c arg"))
    }

    @Test("Detects env -S / --split-string argv injection")
    func envSplitString() {
        #expect(CommandSecurityPolicy.isDangerous(command: "env -S '-i sudo ls'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "env --split-string 'sudo ls'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "/usr/bin/env -S 'printf ok'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "echo ok\nenv -S 'sudo ls'"))

        // Benign env commands
        #expect(!CommandSecurityPolicy.isDangerous(command: "env VAR=1 ls"))
        #expect(!CommandSecurityPolicy.isDangerous(command: "echo env -S foo"))
    }

    @Test("Detects bypasses wrapped in child shell")
    func childShellWrapper() {
        #expect(CommandSecurityPolicy.isDangerous(command: "bash -c 'sudo ls'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "sh -c \"rm -rf /\""))
        #expect(CommandSecurityPolicy.isDangerous(command: "zsh -c $'sudo ls'"))
        #expect(CommandSecurityPolicy.isDangerous(command: "env -i bash -c 'sudo ls'"))

        // Safe child shell commands
        #expect(!CommandSecurityPolicy.isDangerous(command: "bash -c 'echo hello'"))
        #expect(!CommandSecurityPolicy.isDangerous(command: "sh -c 'ls -la'"))
    }

    @Test("Normalizes Unicode homoglyphs and invisible characters")
    func unicodeNormalization() {
        // Full-width characters
        #expect(CommandSecurityPolicy.isDangerous(command: "ｓｕｄｏ ls"))
        // Zero-width space
        #expect(CommandSecurityPolicy.isDangerous(command: "s\u{200B}udo ls"))
    }
}
