using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Windows.Forms;
using Microsoft.Win32;

static class Program
{
    const string Svc = "SysRestoreDriver";
    const string VolumeClassKey = @"SYSTEM\CurrentControlSet\Control\Class\{71a27cdd-812a-11d0-bec7-08002be2092f}";
    const string Title = "重启还原（单机版）";

    static string AppDir;

    [STAThread]
    static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        if (!IsAdmin())
        {
            RelaunchElevated();
            return;
        }

        try
        {
            AppDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
                "RRGuard");
            Directory.CreateDirectory(AppDir);
            ExtractAll();

            if (!ServiceExists())
            {
                DialogResult r = MessageBox.Show(
                    "检测到重启还原驱动还没安装。\r\n\r\n现在自动安装吗？（安装完成后重启一次即可生效）",
                    Title, MessageBoxButtons.YesNo, MessageBoxIcon.Question);
                if (r != DialogResult.Yes)
                    return;

                string err;
                if (!InstallDriver(out err))
                {
                    MessageBox.Show("安装未完成：\r\n" + err +
                        "\r\n\r\n可以稍后手动右键“安装驱动.cmd”，选择“以管理员身份运行”。",
                        Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    return;
                }

                if (MessageBox.Show(
                        "安装完成，重启一次后即进入还原保护（默认保护 C 盘）。\r\n\r\n现在就重启吗？",
                        Title, MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes)
                {
                    Reboot();
                }
                return;
            }

            LaunchManager();
        }
        catch (Exception ex)
        {
            MessageBox.Show("启动失败：" + ex.Message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    static bool IsAdmin()
    {
        try
        {
            WindowsPrincipal p = new WindowsPrincipal(WindowsIdentity.GetCurrent());
            return p.IsInRole(WindowsBuiltInRole.Administrator);
        }
        catch
        {
            return false;
        }
    }

    static void RelaunchElevated()
    {
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo(Assembly.GetExecutingAssembly().Location);
            psi.UseShellExecute = true;
            psi.Verb = "runas";
            Process.Start(psi);
        }
        catch
        {
        }
    }

    static void WriteRes(string resName, string destPath)
    {
        Assembly asm = Assembly.GetExecutingAssembly();
        using (Stream s = asm.GetManifestResourceStream(resName))
        {
            if (s == null)
                throw new Exception("缺少内置资源：" + resName);
            using (FileStream fs = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                byte[] buf = new byte[81920];
                int n;
                while ((n = s.Read(buf, 0, buf.Length)) > 0)
                    fs.Write(buf, 0, n);
            }
        }
        File.SetAttributes(destPath, FileAttributes.Normal);
    }

    static void ExtractAll()
    {
        WriteRes("driver.sys", Path.Combine(AppDir, "SysRestoreDriver.sys"));
        WriteRes("cert.cer", Path.Combine(AppDir, "RRCert.cer"));
        WriteRes("manager.ps1", Path.Combine(AppDir, "RRManager.ps1"));
        WriteRes("install.cmd", Path.Combine(AppDir, "安装驱动.cmd"));
        WriteRes("uninstall.cmd", Path.Combine(AppDir, "卸载驱动.cmd"));
        WriteRes("testsign.cmd", Path.Combine(AppDir, "开启测试签名.cmd"));
        WriteRes("run.bat", Path.Combine(AppDir, "点我运行.bat"));
        WriteRes("readme.txt", Path.Combine(AppDir, "使用说明.txt"));
    }

    static bool ServiceExists()
    {
        using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\" + Svc))
            return k != null;
    }

    static int Run(string file, string args)
    {
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo(file, args);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            using (Process p = Process.Start(psi))
            {
                p.WaitForExit(30000);
                if (!p.HasExited)
                    return -1;
                return p.ExitCode;
            }
        }
        catch
        {
            return -1;
        }
    }

    static bool InstallDriver(out string err)
    {
        err = "";

        // 1. 导入测试证书（当前无正式签名，使用自签名证书）
        string cerPath = Path.Combine(AppDir, "RRCert.cer");
        try
        {
            X509Certificate2 cert = new X509Certificate2(cerPath);
            AddCert(StoreName.Root, cert);
            AddCert(StoreName.TrustedPublisher, cert);
        }
        catch (Exception ex)
        {
            err = "导入证书失败：" + ex.Message;
            return false;
        }

        // 2. 开启测试签名（忽略失败：可能已开启或受 Secure Boot 限制）
        Run("bcdedit.exe", "/set testsigning on");

        // 3. 复制驱动到系统目录
        string dst = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),
                                  @"drivers\SysRestoreDriver.sys");
        try
        {
            File.Copy(Path.Combine(AppDir, "SysRestoreDriver.sys"), dst, true);
        }
        catch (Exception ex)
        {
            err = "复制驱动失败（可能正在被占用）：" + ex.Message;
            return false;
        }

        // 4. 注册为引导启动的卷过滤驱动
        Run("sc.exe", "stop " + Svc);
        Run("sc.exe", "delete " + Svc);
        int rc = Run("sc.exe",
            "create " + Svc +
            " type= kernel start= boot error= normal" +
            " group= \"Storage Volume Filters\"" +
            " binPath= System32\\drivers\\SysRestoreDriver.sys" +
            " DisplayName= \"RRGuard 重启还原驱动\"");
        if (rc != 0)
        {
            err = "注册驱动服务失败（sc 退出码 " + rc + "）。请确认以管理员身份运行。";
            return false;
        }

        // 5. 挂到卷过滤驱动链
        try
        {
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(VolumeClassKey, true))
            {
                if (k == null)
                {
                    err = "找不到卷过滤驱动注册表项。";
                    return false;
                }
                string[] cur = k.GetValue("UpperFilters") as string[];
                bool has = false;
                if (cur != null)
                {
                    for (int i = 0; i < cur.Length; i++)
                        if (string.Equals(cur[i], Svc, StringComparison.OrdinalIgnoreCase))
                            has = true;
                }
                if (!has)
                {
                    string[] nv;
                    if (cur == null || cur.Length == 0)
                    {
                        nv = new string[] { Svc };
                    }
                    else
                    {
                        nv = new string[cur.Length + 1];
                        Array.Copy(cur, nv, cur.Length);
                        nv[cur.Length] = Svc;
                    }
                    k.SetValue("UpperFilters", nv, RegistryValueKind.MultiString);
                }
            }
        }
        catch (Exception ex)
        {
            err = "写入卷过滤注册表失败：" + ex.Message;
            return false;
        }

        // 6. 默认保护 C 盘（若尚未设置）
        try
        {
            string stateFile = Path.Combine(
                Environment.GetEnvironmentVariable("SystemDrive") + "\\",
                "_qh_protect_state.data");
            if (!File.Exists(stateFile))
            {
                byte[] b = new byte[1048576];
                b[0] = 1;
                File.WriteAllBytes(stateFile, b);
                File.SetAttributes(stateFile, FileAttributes.Hidden | FileAttributes.System);
            }
        }
        catch
        {
        }

        return true;
    }

    static void AddCert(StoreName name, X509Certificate2 cert)
    {
        X509Store store = new X509Store(name, StoreLocation.LocalMachine);
        try
        {
            store.Open(OpenFlags.ReadWrite);
            store.Add(cert);
        }
        finally
        {
            store.Close();
        }
    }

    static void Reboot()
    {
        Run("shutdown.exe", "/r /t 10 /c \"重启还原：安装完成，重启后生效\"");
    }

    static void LaunchManager()
    {
        string ps = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.System),
            @"WindowsPowerShell\v1.0\powershell.exe");
        if (!File.Exists(ps))
            ps = "powershell.exe";
        string script = Path.Combine(AppDir, "RRManager.ps1");
        if (!File.Exists(script))
            throw new Exception("找不到管理程序：" + script);

        ProcessStartInfo psi = new ProcessStartInfo(ps,
            "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\"");
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.WindowStyle = ProcessWindowStyle.Hidden;
        Process.Start(psi);
    }
}
