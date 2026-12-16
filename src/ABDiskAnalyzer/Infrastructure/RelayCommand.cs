using System.Windows.Input;

namespace ABDiskAnalyzer.Infrastructure;

/// <summary>Minimal dependency-free ICommand implementation.</summary>
public sealed class RelayCommand : ICommand
{
    private readonly Action<object?> _execute;
    private readonly Func<object?, bool>? _canExecute;

    public RelayCommand(Action<object?> execute, Func<object?, bool>? canExecute = null)
    {
        _execute = execute;
        _canExecute = canExecute;
    }

    public event EventHandler? CanExecuteChanged
    {
        add { CommandManager.RequerySuggested += value; }
        remove { CommandManager.RequerySuggested -= value; }
    }

    public bool CanExecute(object? parameter) => _canExecute?.Invoke(parameter) ?? true;
    public void Execute(object? parameter) => _execute(parameter);
}

/// <summary>Async-safe relay command that prevents overlapping executions.</summary>
public sealed class AsyncRelayCommand : System.Windows.Input.ICommand
{
    private readonly Func<Task> _execute;
    private readonly Func<bool>? _canExecute;
    private int _running;

    public AsyncRelayCommand(Func<Task> execute, Func<bool>? canExecute = null)
    {
        _execute = execute;
        _canExecute = canExecute;
    }

    public event EventHandler? CanExecuteChanged
    {
        add { System.Windows.Input.CommandManager.RequerySuggested += value; }
        remove { System.Windows.Input.CommandManager.RequerySuggested -= value; }
    }

    public bool CanExecute(object? parameter) =>
        System.Threading.Interlocked.CompareExchange(ref _running, 0, 0) == 0 &&
        (_canExecute?.Invoke() ?? true);

    public async void Execute(object? parameter)
    {
        if (System.Threading.Interlocked.CompareExchange(ref _running, 1, 0) != 0) return;
        try { await _execute(); }
        finally { System.Threading.Volatile.Write(ref _running, 0); }
    }
}