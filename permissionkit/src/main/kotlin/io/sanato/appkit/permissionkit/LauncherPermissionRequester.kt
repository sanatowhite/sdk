package io.sanato.appkit.permissionkit

import androidx.activity.compose.ManagedActivityResultLauncher
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * Bridges the launcher a Compose host already owns into a [PermissionRequester]:
 *
 * ```kotlin
 * val holder = remember { mutableStateOf<LauncherPermissionRequester?>(null) }
 * val launcher = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
 *     holder.value?.onResult(it)
 * }
 * val coordinator = remember(launcher) {
 *     LauncherPermissionRequester(launcher)
 *         .also { holder.value = it }
 *         .let { PermissionCoordinator(AndroidPermissionGateway(activity, it)) }
 * }
 * ```
 *
 * The `holder` exists because the launcher's callback needs the requester and the requester needs
 * the launcher; `README.md` has the full recipe and explains each line. This class is **not**
 * `@Composable` and holds no view state: the launcher belongs to the host's composition (library
 * views stay stateless — see the repo's rule for `:core-ui` and friends), and this adapter only
 * turns the launcher's callback-style API into the suspending one [PermissionRequester] promises.
 *
 * Requests are serialized: if a dialog is already open, the next `request` waits for it, because
 * Android can only show one permission prompt at a time and a second `launch` on a live launcher
 * would be dropped without any result.
 *
 * A request whose caller is cancelled is abandoned — the OS dialog may still be open, its result
 * arrives with nothing waiting, and [onResult] drops it. Ask again and the gateway re-reads the
 * real status first, so nothing is lost.
 */
class LauncherPermissionRequester(
    private val launcher: ManagedActivityResultLauncher<Array<String>, Map<String, Boolean>>,
) : PermissionRequester {
    private val gate = Any()
    private val dialogLock = Mutex()
    private var pending: CompletableDeferred<Map<String, Boolean>>? = null

    override suspend fun request(permissions: List<String>): Map<String, Boolean> =
        dialogLock.withLock {
            val deferred = CompletableDeferred<Map<String, Boolean>>()
            synchronized(gate) { pending = deferred }
            try {
                // launch() must happen on the main thread; immediate keeps the no-op case free.
                withContext(Dispatchers.Main.immediate) { launcher.launch(permissions.toTypedArray()) }
                deferred.await()
            } finally {
                synchronized(gate) { if (pending === deferred) pending = null }
            }
        }

    /**
     * Feed the launcher's result here — i.e. call it from the `rememberLauncherForActivityResult`
     * callback. Non-suspending and safe to call from the main thread. A result with nothing pending
     * (cancelled caller) is dropped.
     */
    fun onResult(result: Map<String, Boolean>) {
        val deferred = synchronized(gate) { pending }
        deferred?.complete(result)
    }
}
