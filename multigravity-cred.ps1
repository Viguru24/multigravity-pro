# Per-profile swap of the shared Windows Credential Manager entry used by Antigravity.
# Each profile's token is stored DPAPI-encrypted (current user) in <profile>\.cred-gemini.bin
Add-Type -AssemblyName System.Security
if (-not ("MgCred" -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class MgCred {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct CREDENTIAL {
    public int Flags; public int Type; public string TargetName; public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public int CredentialBlobSize; public IntPtr CredentialBlob; public int Persist;
    public int AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
  }
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  static extern bool CredRead(string t, int type, int flags, out IntPtr p);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  static extern bool CredWrite(ref CREDENTIAL c, int flags);
  [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  static extern bool CredDelete(string t, int type, int flags);
  [DllImport("advapi32.dll")] static extern void CredFree(IntPtr p);
  // returns [username, base64 blob] or null
  public static string[] Read(string target) {
    IntPtr p;
    if (!CredRead(target, 1, 0, out p)) return null;
    try {
      CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
      byte[] b = new byte[c.CredentialBlobSize];
      if (c.CredentialBlobSize > 0) Marshal.Copy(c.CredentialBlob, b, 0, b.Length);
      return new string[] { c.UserName ?? "", Convert.ToBase64String(b) };
    } finally { CredFree(p); }
  }
  public static void Write(string target, string user, byte[] blob) {
    CREDENTIAL c = new CREDENTIAL();
    c.Type = 1; c.TargetName = target; c.UserName = user; c.Persist = 2;
    c.CredentialBlobSize = blob.Length;
    c.CredentialBlob = Marshal.AllocHGlobal(blob.Length > 0 ? blob.Length : 1);
    Marshal.Copy(blob, 0, c.CredentialBlob, blob.Length);
    try { if (!CredWrite(ref c, 0)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()); }
    finally { Marshal.FreeHGlobal(c.CredentialBlob); }
  }
  public static void Delete(string target) { CredDelete(target, 1, 0); }
}
"@
}

$script:MgTargets = @("gemini:antigravity-unified", "gemini:antigravity")
$script:MgTarget = $script:MgTargets[0]

function Get-TokenEmailFromBlob {
    param([string]$B64)
    if ([string]::IsNullOrWhiteSpace($B64)) { return $null }
    try {
        $jsonBytes = [Convert]::FromBase64String($B64)
        $jsonStr = [Text.Encoding]::UTF8.GetString($jsonBytes)
        $obj = ConvertFrom-Json $jsonStr -ErrorAction Stop
        if ($obj.id_token_email) {
            return $obj.id_token_email.Trim().ToLowerInvariant()
        }
    } catch {}
    return $null
}

function Get-ProfileSavedEmail {
    param($ProfileDir)
    $f = Join-Path $ProfileDir ".cred-gemini.bin"
    if (Test-Path $f) {
        try {
            $plain = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($f), $null, 'CurrentUser'))
            $parts = $plain -split "`n", 2
            $email = Get-TokenEmailFromBlob $parts[1]
            if ($email) { return $email }
        } catch {}
    }
    $storage = Join-Path $ProfileDir "AppData\Roaming\Antigravity\app_storage.json"
    if (Test-Path $storage) {
        try {
            $raw = Get-Content $storage -Raw
            $obj = ConvertFrom-Json $raw
            if ($obj."agy.onboarding.lastLoginUsername") {
                return $obj."agy.onboarding.lastLoginUsername".Trim().ToLowerInvariant()
            }
        } catch {}
    }
    return $null
}

function Sync-ProfileAppStorage {
    param($ProfileDir, [string]$Email)
    if ([string]::IsNullOrWhiteSpace($Email)) { return }
    $storageDir = Join-Path $ProfileDir "AppData\Roaming\Antigravity"
    $storage = Join-Path $storageDir "app_storage.json"
    if (-not (Test-Path $storageDir)) {
        New-Item -ItemType Directory -Force -Path $storageDir -ErrorAction SilentlyContinue | Out-Null
    }
    try {
        $obj = [ordered]@{}
        if (Test-Path $storage) {
            $raw = Get-Content $storage -Raw
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $obj = ConvertFrom-Json $raw
            }
        }
        if ($obj."agy.onboarding.lastLoginUsername" -ne $Email) {
            $obj."agy.onboarding.lastLoginUsername" = $Email
            $newJson = ConvertTo-Json $obj -Depth 10
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [IO.File]::WriteAllText($storage, $newJson, $utf8NoBom)
        }
    } catch {}
}

function Save-CurrentCredToOwner {
    param($Base)
    $r = $null
    foreach ($t in $script:MgTargets) {
        $cand = [MgCred]::Read($t)
        if ($cand -and $cand[1]) { $r = $cand; break }
    }
    if (-not $r -or -not $r[1]) { return }
    $currentEmail = Get-TokenEmailFromBlob $r[1]
    if (-not $currentEmail) { return }

    if (-not (Test-Path $Base)) { return }
    $profiles = Get-ChildItem -Directory -Path $Base | Where-Object { $_.Name -ne ".templates" }
    
    # 1. Look for exact email match in profile files
    $matchedProfile = $null
    foreach ($p in $profiles) {
        $pEmail = Get-ProfileSavedEmail $p.FullName
        if ($pEmail -and ($pEmail -eq $currentEmail)) {
            $matchedProfile = $p.FullName
            break
        }
    }
    
    # 2. If no exact email match, match by profile name in email
    if (-not $matchedProfile) {
        foreach ($p in $profiles) {
            $pName = $p.Name.ToLowerInvariant()
            $prefix = $currentEmail.Split('@')[0]
            if ($prefix.Contains($pName) -or $pName.Contains($prefix)) {
                $matchedProfile = $p.FullName
                break
            }
        }
    }

    if ($matchedProfile) {
        $plain = [Text.Encoding]::UTF8.GetBytes(($r[0] + "`n" + $r[1]))
        $enc = [Security.Cryptography.ProtectedData]::Protect($plain, $null, 'CurrentUser')
        [IO.File]::WriteAllBytes("$matchedProfile\.cred-gemini.bin", $enc)
        Sync-ProfileAppStorage $matchedProfile $currentEmail
    }
}

function Restore-ProfileCred {
    param($ProfileDir)
    $f = Join-Path $ProfileDir ".cred-gemini.bin"
    if (Test-Path $f) {
        $plain = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($f), $null, 'CurrentUser'))
        $parts = $plain -split "`n", 2
        foreach ($t in $script:MgTargets) {
            [MgCred]::Write($t, $parts[0], [Convert]::FromBase64String($parts[1]))
        }
        $email = Get-TokenEmailFromBlob $parts[1]
        if ($email) {
            Sync-ProfileAppStorage $ProfileDir $email
        }
    } else {
        foreach ($t in $script:MgTargets) {
            [MgCred]::Delete($t)
        }
    }
}

function Switch-ProfileCred {
    param($Base, $Profile)
    # Always save current credential to its rightful owner first
    Save-CurrentCredToOwner $Base

    # Restore the target profile's credentials to Windows Credential Manager
    $targetDir = Join-Path $Base $Profile
    Restore-ProfileCred $targetDir

    # Update active marker
    Set-Content -Path (Join-Path $Base ".active-cred-profile") -Value $Profile -NoNewline
}
