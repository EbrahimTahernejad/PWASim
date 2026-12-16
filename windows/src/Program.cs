using Avalonia;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Themes.Fluent;

namespace PWASim;

public static class Program
{
    [STAThread]
    public static int Main(string[] args)
    {
        // `PWASim mcp`: the stdio MCP server agents start. No window.
        if (args.Length > 0 && args[0] == "mcp") return McpBridge.Run(new Args(args));
        // `PWASim install-webkit` downloads the engine ahead of time (CI, offline machines).
        if (args.Length > 0 && args[0] == "install-webkit") return Engine.EnsureBrowser();
        return AppBuilder.Configure(() => new App(new Args(args)))
            .UsePlatformDetect()
            .LogToTrace()
            .StartWithClassicDesktopLifetime(args);
    }
}

public sealed class App : Application
{
    readonly Args _args;
    public App(Args args) { _args = args; }

    public override void Initialize()
    {
        Styles.Add(new FluentTheme());
        Name = "PWASim";
    }

    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is IClassicDesktopStyleApplicationLifetime desktop)
            desktop.MainWindow = new MainWindow(_args);
        base.OnFrameworkInitializationCompleted();
    }
}
