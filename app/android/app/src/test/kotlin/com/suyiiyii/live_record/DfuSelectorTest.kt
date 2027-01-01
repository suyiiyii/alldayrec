package com.suyiiyii.live_record

import no.nordicsemi.android.dfu.DfuDeviceSelector
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DfuSelectorTest {
    private val original = "C0:11:22:33:AB:12"
    private val incremented = "C0:11:22:33:AB:13"
    private val factoryBootloader = "DE:44:55:66:AB:13"
    private val legacy = "23d1bcea5f782315deef121230150000".chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private fun field(type: Int, bytes: ByteArray) = byteArrayOf((bytes.size + 1).toByte(), type.toByte()) + bytes
    private fun matches(record: ByteArray, address: String = factoryBootloader, cached: String? = null) =
        matchesBootloader(address, original, incremented, record) { cached }

    @Test fun keepsNordicAddressesWithoutServiceData() {
        assertTrue(matches(byteArrayOf(), original))
        assertTrue(matches(byteArrayOf(), incremented))
        assertFalse(matches(byteArrayOf()))
    }

    @Test fun findsFactoryBootloaderAfterRotation() {
        val ada = field(9, "AdaDFU".toByteArray())
        assertTrue(matches(byteArrayOf(2, 1, 6) + field(7, legacy) + ada))
        assertTrue(matches(field(7, legacy) + ada, cached = "LR-R2C-AB12"))
        assertTrue(matches(field(7, legacy) + byteArrayOf(0)))
        assertTrue(matches(ada + field(6, ByteArray(16) + legacy)))
        assertTrue(matches(field(3, byteArrayOf(0x0f, 0x18, 0x30, 0x15))))
    }

    @Test fun excludesRunningFirmwareInEitherFieldOrder() {
        assertFalse(matches(field(7, legacy) + field(9, "LR-R2C-AB12".toByteArray())))
        assertFalse(matches(field(8, "LR-R2C".toByteArray()) + field(7, legacy)))
        assertFalse(matches(field(7, legacy), cached = "LR-R2C-AB12"))
    }

    @Test fun ignoresUnrelatedOrTruncatedRecords() {
        assertFalse(matches(field(9, "AdaDFU".toByteArray())))
        assertFalse(matches(field(0xff, legacy)))
        assertFalse(matches(field(7, legacy.clone().apply { this[0] = 0 })))
        assertFalse(matches(field(7, legacy).copyOf(17)))
        assertFalse(matches(field(7, legacy + byteArrayOf(1))))
        assertFalse(matches(field(2, byteArrayOf(0x30, 0x15, 0))))
        assertFalse(matches(field(7, legacy) + byteArrayOf(8, 9)))
    }

    @Test fun nordicScannerDoesNotPrefilterByAddress() {
        // Recheck both paths on library upgrades. JVM Android stubs cannot run a BLE scan.
        val selector = DfuDeviceSelector::class.java
        assertFalse(selector.methods.any { it.name == "getScanFilters" })
        val scanner = checkNotNull(selector.getResourceAsStream("internal/scanner/BootloaderScannerLollipop.class"))
        val bytecode = scanner.use { it.readBytes().toString(Charsets.ISO_8859_1) }
        assertTrue(bytecode.contains("startScan"))
        assertFalse(bytecode.contains("setDeviceAddress"))
    }
}
