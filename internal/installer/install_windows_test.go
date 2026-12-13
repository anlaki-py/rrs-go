//go:build windows

package installer_test

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestInstallPS1(t *testing.T) {
	repoRoot, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatalf("resolve repo root: %v", err)
	}
	scriptPath := filepath.Join(repoRoot, "install.ps1")
	scriptBytes, err := os.ReadFile(scriptPath)
	if err != nil {
		t.Fatalf("read install.ps1: %v", err)
	}

	buildDir := t.TempDir()
	v1Binary := filepath.Join(buildDir, "rrs-v1.exe")
	v2Binary := filepath.Join(buildDir, "rrs-v2.exe")
	buildBinary(t, repoRoot, v1Binary, "v0.0.1-test")
	buildBinary(t, repoRoot, v2Binary, "v0.0.2-test")

	v1Bytes, err := os.ReadFile(v1Binary)
	if err != nil {
		t.Fatalf("read v1 binary: %v", err)
	}
	v2Bytes, err := os.ReadFile(v2Binary)
	if err != nil {
		t.Fatalf("read v2 binary: %v", err)
	}

	v1Hash := sha256Hex(v1Bytes)
	v2Hash := sha256Hex(v2Bytes)
	v1Checksums := fmt.Sprintf("%s  rrs-windows-amd64.exe\n", v1Hash)
	v2Checksums := fmt.Sprintf("%s  rrs-windows-amd64.exe\n", v2Hash)
	badChecksums := fmt.Sprintf("%s  rrs-windows-amd64.exe\n", strings.Repeat("0", 64))

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/install.ps1":
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			_, _ = w.Write(scriptBytes)
		case "/releases/latest/download/rrs-windows-amd64.exe":
			http.Redirect(w, r, "/releases/download/v0.0.1-test/rrs-windows-amd64.exe", http.StatusFound)
		case "/releases/latest/download/checksums.txt":
			http.Redirect(w, r, "/releases/download/v0.0.1-test/checksums.txt", http.StatusFound)
		case "/releases/download/v0.0.1-test/rrs-windows-amd64.exe":
			_, _ = w.Write(v1Bytes)
		case "/releases/download/v0.0.1-test/checksums.txt":
			_, _ = w.Write([]byte(v1Checksums))
		case "/releases/download/v0.0.2-test/rrs-windows-amd64.exe":
			_, _ = w.Write(v2Bytes)
		case "/releases/download/v0.0.2-test/checksums.txt":
			_, _ = w.Write([]byte(v2Checksums))
		case "/releases/download/v0.0.9-bad/rrs-windows-amd64.exe":
			_, _ = w.Write(v1Bytes)
		case "/releases/download/v0.0.9-bad/checksums.txt":
			_, _ = w.Write([]byte(badChecksums))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	shells := discoverPowerShells(t)
	for _, shell := range shells {
		shell := shell
		t.Run(shell.name, func(t *testing.T) {
			installDir := filepath.Join(t.TempDir(), "bin")
			baseEnv := append(os.Environ(),
				"RRS_RELEASES_URL="+server.URL+"/releases",
				"RRS_INSTALL_DIR="+installDir,
				"RRS_NO_MODIFY_PATH=1",
			)

			// 1. Fresh install via `irm ... | iex` (the copy-paste user flow).
			out, err := runPowerShell(shell.exe, fmt.Sprintf("irm '%s/install.ps1' | iex", server.URL), baseEnv)
			if err != nil {
				t.Fatalf("fresh irm|iex install failed: %v\noutput:\n%s", err, out)
			}
			assertInstalledVersion(t, filepath.Join(installDir, "rrs.exe"), "v0.0.1-test")

			// 2. Idempotent re-run reports already installed.
			out, err = runPowerShell(shell.exe, fmt.Sprintf("& '%s'", scriptPath), baseEnv)
			if err != nil {
				t.Fatalf("idempotent reinstall failed: %v\noutput:\n%s", err, out)
			}
			if !strings.Contains(out, "already installed") {
				t.Fatalf("expected already-installed log, got:\n%s", out)
			}

			// 3. Pinned version upgrade replaces binary atomically.
			upgradeEnv := append(baseEnv, "RRS_VERSION=v0.0.2-test")
			out, err = runPowerShell(shell.exe, fmt.Sprintf("& '%s'", scriptPath), upgradeEnv)
			if err != nil {
				t.Fatalf("pinned upgrade failed: %v\noutput:\n%s", err, out)
			}
			assertInstalledVersion(t, filepath.Join(installDir, "rrs.exe"), "v0.0.2-test")

			// 4. Checksum mismatch fails and preserves the previously installed binary.
			badEnv := append(baseEnv, "RRS_VERSION=v0.0.9-bad")
			out, err = runPowerShell(shell.exe, fmt.Sprintf("& '%s'", scriptPath), badEnv)
			if err == nil {
				t.Fatalf("expected checksum mismatch to fail, but it succeeded:\n%s", out)
			}
			if !strings.Contains(out, "checksum mismatch") {
				t.Fatalf("expected checksum mismatch error, got:\n%s", out)
			}
			assertInstalledVersion(t, filepath.Join(installDir, "rrs.exe"), "v0.0.2-test")

			// 5. Invalid RRS_VERSION tag is rejected.
			invalidTagEnv := append(baseEnv, "RRS_VERSION=../evil")
			out, err = runPowerShell(shell.exe, fmt.Sprintf("& '%s'", scriptPath), invalidTagEnv)
			if err == nil {
				t.Fatalf("expected invalid RRS_VERSION to fail, but it succeeded:\n%s", out)
			}

			// 6. Relative RRS_INSTALL_DIR is rejected.
			relDirEnv := append(os.Environ(),
				"RRS_RELEASES_URL="+server.URL+"/releases",
				"RRS_INSTALL_DIR=relative\\bin",
				"RRS_NO_MODIFY_PATH=1",
			)
			out, err = runPowerShell(shell.exe, fmt.Sprintf("& '%s'", scriptPath), relDirEnv)
			if err == nil {
				t.Fatalf("expected relative RRS_INSTALL_DIR to fail, but it succeeded:\n%s", out)
			}

			// 7. No leftover temporary staged files in installDir.
			entries, err := os.ReadDir(installDir)
			if err != nil {
				t.Fatalf("read install dir: %v", err)
			}
			if len(entries) != 1 || entries[0].Name() != "rrs.exe" {
				t.Fatalf("unexpected files in install dir: %v", entries)
			}
		})
	}
}

type powerShellBin struct {
	name string
	exe  string
}

func discoverPowerShells(t *testing.T) []powerShellBin {
	t.Helper()
	var found []powerShellBin
	for _, candidate := range []struct {
		name string
		bin  string
	}{
		{name: "powershell5", bin: "powershell.exe"},
		{name: "pwsh", bin: "pwsh.exe"},
	} {
		if path, err := exec.LookPath(candidate.bin); err == nil {
			found = append(found, powerShellBin{name: candidate.name, exe: path})
		}
	}
	if len(found) == 0 {
		t.Fatal("neither powershell.exe nor pwsh.exe found in PATH")
	}
	return found
}

func runPowerShell(exe, command string, env []string) (string, error) {
	cmd := exec.Command(exe, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", command)
	cmd.Env = env
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func buildBinary(t *testing.T, repoRoot, outputPath, version string) {
	t.Helper()
	cmd := exec.Command("go", "build",
		"-ldflags=-X github.com/anlaki-py/rrs-go/internal/buildinfo.Version="+version,
		"-o", outputPath,
		"./cmd/rrs",
	)
	cmd.Dir = repoRoot
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("build test binary %s: %v\n%s", version, err, string(out))
	}
}

func assertInstalledVersion(t *testing.T, binaryPath, want string) {
	t.Helper()
	cmd := exec.Command(binaryPath, "--version")
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("run %s --version: %v\n%s", binaryPath, err, string(out))
	}
	got := strings.TrimSpace(string(out))
	if got != want {
		t.Fatalf("%s --version = %q, want %q", binaryPath, got, want)
	}
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}
