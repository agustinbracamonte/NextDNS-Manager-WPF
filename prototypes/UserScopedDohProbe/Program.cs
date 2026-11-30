using System.Net;
using System.Net.Sockets;

namespace UserScopedDohProbe;

internal static class Program
{
    private const int UsageError = 2;
    private const int QueryError = 3;
    private const int TimeoutError = 4;

    private static async Task<int> Main(string[] args)
    {
        if (args.Length == 1 && args[0] == "--self-test")
        {
            try
            {
                await DohSelfTest.RunAsync();
                Console.WriteLine("SELF-TEST-OK");
                return 0;
            }
            catch
            {
                Console.Error.WriteLine("SELF-TEST-FAIL");
                return QueryError;
            }
        }

        if (args.Length == 1 && (args[0] is "--help" or "-h"))
        {
            PrintUsage();
            return 0;
        }

        if (!TryParseArguments(args, out QueryOptions? options))
        {
            Console.Error.WriteLine("Argumentos no válidos. Usa --help para ver el uso.");
            return UsageError;
        }

        string profile;
        if (options!.ReadProfileFromStandardInput)
        {
            if (!Console.IsInputRedirected || !TryReadProfileFromStandardInput(out profile))
            {
                Console.Error.WriteLine("Se requiere una única línea de perfil en stdin.");
                return UsageError;
            }
        }
        else
        {
            if (Console.IsInputRedirected)
            {
                Console.Error.WriteLine("Con stdin redirigido, indica --profile-stdin.");
                return UsageError;
            }
            profile = ReadProfilePrompt();
        }

        if (!DohQueryValidator.IsValidProfile(profile))
        {
            Console.Error.WriteLine("El perfil debe ser un ID NextDNS de seis caracteres hexadecimales.");
            return UsageError;
        }

        if (!DohQueryValidator.TryNormalizeDomain(options.Domain, out string normalizedDomain))
        {
            Console.Error.WriteLine("El nombre DNS no es válido.");
            return UsageError;
        }

        try
        {
            using var client = new DohDnsClient();
            DnsQueryResult result = await client.QueryAsync(
                profile,
                normalizedDomain,
                options.Type,
                TimeSpan.FromSeconds(options.TimeoutSeconds));

            _ = result;
            Console.WriteLine("Consulta DNS de prueba completada.");
            return 0;
        }
        catch (OperationCanceledException)
        {
            Console.Error.WriteLine("La consulta DNS de prueba agotó el tiempo de espera.");
            return TimeoutError;
        }
        catch (HttpRequestException)
        {
            Console.Error.WriteLine("No se pudo completar la consulta DNS de prueba por HTTPS.");
            return QueryError;
        }
        catch (InvalidDataException)
        {
            Console.Error.WriteLine("El servidor devolvió una respuesta DNS no válida.");
            return QueryError;
        }
        catch (SocketException)
        {
            Console.Error.WriteLine("No se pudo resolver el servidor DoH o establecer la conexión.");
            return QueryError;
        }
    }

    private static bool TryParseArguments(string[] args, out QueryOptions? options)
    {
        options = null;
        string? domain = null;
        bool readProfileFromStandardInput = false;
        DnsQueryType type = DnsQueryType.A;
        int timeoutSeconds = 8;

        for (int index = 0; index < args.Length; index++)
        {
            string option = args[index];
            if (option == "--profile-stdin")
            {
                if (readProfileFromStandardInput) return false;
                readProfileFromStandardInput = true;
                continue;
            }

            if (index + 1 >= args.Length) return false;
            string value = args[++index];
            switch (option)
            {
                case "--name" when domain is null:
                    domain = value;
                    break;
                case "--type":
                    if (!Enum.TryParse(value, ignoreCase: true, out type) || !Enum.IsDefined(type)) return false;
                    break;
                case "--timeout-seconds":
                    if (!int.TryParse(value, out timeoutSeconds) || timeoutSeconds is < 1 or > 30) return false;
                    break;
                default:
                    return false;
            }
        }

        if (string.IsNullOrWhiteSpace(domain)) return false;
        options = new QueryOptions(readProfileFromStandardInput, domain, type, timeoutSeconds);
        return true;
    }

    private static string ReadProfilePrompt()
    {
        Console.Write("ID de perfil NextDNS (entrada oculta; no se guarda): ");

        var chars = new List<char>();
        while (true)
        {
            ConsoleKeyInfo key = Console.ReadKey(intercept: true);
            if (key.Key is ConsoleKey.Enter)
            {
                Console.WriteLine();
                return new string(chars.ToArray());
            }
            if (key.Key is ConsoleKey.Backspace)
            {
                if (chars.Count > 0) chars.RemoveAt(chars.Count - 1);
                continue;
            }
            if (!char.IsControl(key.KeyChar)) chars.Add(key.KeyChar);
        }
    }

    private static bool TryReadProfileFromStandardInput(out string profile)
    {
        profile = string.Empty;
        string? line = Console.ReadLine();
        if (line is null || Console.ReadLine() is not null) return false;
        profile = line;
        return true;
    }

    private static void PrintUsage()
    {
        Console.WriteLine("UserScopedDohProbe: ejecuta una única consulta DNS de prueba por HTTPS.");
        Console.WriteLine("No configura DNS de Windows ni cambia interfaces, servicios o el sistema.");
        Console.WriteLine("Uso: UserScopedDohProbe --name <dominio> [--profile-stdin] [--type A|AAAA] [--timeout-seconds 1..30]");
        Console.WriteLine("Sin --profile-stdin solicita el ID con entrada oculta. El ID no se guarda ni se registra.");
        Console.WriteLine("El modo --self-test usa un perfil sintético y transporte simulado, sin red.");
    }

    private sealed record QueryOptions(bool ReadProfileFromStandardInput, string Domain, DnsQueryType Type, int TimeoutSeconds);
}
