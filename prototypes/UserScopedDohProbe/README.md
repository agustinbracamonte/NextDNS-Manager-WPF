# UserScopedDohProbe

Prototipo de consola autónomo para realizar **una consulta DNS de prueba por HTTPS** al endpoint de un perfil NextDNS. El proceso que ejecuta la consulta es el usuario que inició la consola; el perfil se proporciona para esa solicitud.

Esta herramienta no configura DNS de Windows, no cambia interfaces ni el Registro, no instala o controla servicios y no cambia el resolver predeterminado. Una consulta correcta solo demuestra que este proceso pudo consultar ese endpoint. **No demuestra aislamiento DNS por usuario ni brinda protección global.**

## Ejecución

Desde la raíz del repositorio, usando el SDK .NET 10:

```powershell
dotnet run --project .\prototypes\UserScopedDohProbe\UserScopedDohProbe.csproj -c Release -- --name example.com --type A
```

La consola solicita el ID con entrada oculta. Para mantenerlo fuera de la línea de comandos, se puede entregar una sola línea por stdin:

```powershell
Get-Content .\profile-id.txt -Raw | dotnet run --project .\prototypes\UserScopedDohProbe\UserScopedDohProbe.csproj -c Release -- --name example.com --profile-stdin --timeout-seconds 5
```

El programa valida que el perfil tenga seis caracteres hexadecimales y que el nombre sea un dominio DNS, no una URL. Envía una consulta DNS binaria `application/dns-message` a `https://dns.nextdns.io/<perfil>`. No guarda ni escribe un log. La salida solo indica que la consulta terminó; no imprime el perfil, nombre consultado ni respuesta.

Exit codes: `0` respuesta DNS válida (incluido NXDOMAIN), `2` argumentos/validación, `3` fallo HTTP o respuesta inválida, `4` timeout.

## Verificación sin red

El modo de consola usa un perfil y dominio sintéticos con un transporte HTTP simulado. No lee stdin, no requiere credenciales y no abre sockets:

```powershell
dotnet run --project .\prototypes\UserScopedDohProbe\UserScopedDohProbe.csproj -c Release -- --self-test
```

Salida de éxito: `SELF-TEST-OK`, exit code `0`. Cualquier fallo devuelve exit code distinto de cero.

Las pruebas de aserciones adicionales también usan un `HttpMessageHandler` simulado:

```powershell
dotnet run --project .\tests\UserScopedDohProbeTests\UserScopedDohProbeTests.csproj -c Release
```

No consultan Internet ni requieren un perfil real.
