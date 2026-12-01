# WFP DNS Observer

Prototipo de consola **solo de observación**. Consulta el historial de eventos de diagnóstico que WFP ya tenga disponible con `netsh wfp show netevents`, limitado a eventos con puerto remoto 53 y una ventana reciente. Resume TCP/UDP, tipo classify y presencia de identidad de usuario.

El programa no inicia una captura, no cambia opciones globales de WFP, no agrega filtros ni callouts, no instala drivers, no modifica DNS, adaptadores, firewall, `HOSTS` ni el registro. `netsh` escribe su XML de salida en un archivo temporal aleatorio; el observer lo lee en memoria y lo elimina en `finally`, sin mostrarlo ni adjuntarlo como artefacto. No forma parte del instalador. No requiere ni distribuye un driver.

## Alcance de la atribución

WFP puede incluir `userId` y `appId` en el encabezado de ciertos eventos. El observer usa el SID solo como clave en memoria y presenta alias efímeros (`User1`, `User2`) para esa ejecución. No escribe SID, ruta de aplicación, puerto de origen o nombre consultado en su salida. Los nombres DNS no forman parte de los metadatos de estos eventos.

La atribución describe el usuario que WFP asocia al evento. No demuestra que sea el usuario que inició una consulta atendida por DNS Client (`Dnscache`), ni que se haya observado cada resolución. WFP conserva un historial diagnóstico pequeño y circular. La documentación de Microsoft describe principalmente eventos de paquetes descartados e IPsec; un evento permitido puede aparecer en algunos escenarios, pero su ausencia no implica que el flujo no haya ocurrido. DoH propio de aplicaciones y otros transportes no se cubren con el filtro de puerto 53.

`status=not-observed` significa únicamente que la consulta a la ventana del historial no devolvió eventos TCP/UDP coincidentes que el observer pudiera leer. Es un resultado inconcluso, no una prueba de ausencia de DNS, de aislamiento ni de una falla de WFP.

Si `netsh` no puede enumerar eventos, el observer consulta de forma read-only la opción `FWPM_ENGINE_COLLECT_NET_EVENTS` y clasifica los mensajes reconocidos sin imprimirlos. Para diagnóstico solo emite motivo, estado del archivo de salida y longitudes de stdout/stderr; nunca copia el texto ni el XML al log. Una colección desactivada confirmada, acceso denegado reconocido o XML válido sin eventos se marca `WFP-SNAPSHOT-INCONCLUSIVE` con código 5 y warning en CI. Un comando inválido o una causa desconocida sigue haciendo fallar el step; el observer nunca activa la colección.

## Uso

Desde la raíz del repositorio, en un runner Windows hospedado y descartable o VM de pruebas:

```powershell
dotnet run --project .\prototypes\WfpDnsObserver\WfpDnsObserver\WfpDnsObserver.csproj -c Release -- --snapshot --window-seconds 60
```

Para una comprobación local sin acceso a WFP:

```powershell
dotnet run --project .\prototypes\WfpDnsObserver\WfpDnsObserver\WfpDnsObserver.csproj -c Release -- --help
dotnet run --project .\prototypes\WfpDnsObserver\WfpDnsObserver\WfpDnsObserver.csproj -c Release -- --self-test
```

La inspección de eventos en vivo se limita al workflow manual `.github/workflows/wfp-dns-observer.yml`, que corre en un runner efímero. No ejecutes `--snapshot` en un equipo de producción.

## Pruebas

```powershell
dotnet run --project .\tests\WfpDnsObserverTests\WfpDnsObserverTests.csproj -c Release
```

Las pruebas usan XML sintético y no abren sockets, no consultan DNS y no invocan WFP.

## Referencias oficiales

- [WFP Logging](https://learn.microsoft.com/en-us/windows/win32/fwp/logging)
- [netsh wfp](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/netsh-wfp)
- [FWPM_NET_EVENT_HEADER2](https://learn.microsoft.com/en-us/windows/win32/api/fwpmtypes/ns-fwpmtypes-fwpm_net_event_header2)
- [FWPM_NET_EVENT_ENUM_TEMPLATE0](https://learn.microsoft.com/en-us/windows/win32/api/fwpmtypes/ns-fwpmtypes-fwpm_net_event_enum_template0)
- [WFP basic operation](https://learn.microsoft.com/en-us/windows/win32/fwp/basic-operation)
