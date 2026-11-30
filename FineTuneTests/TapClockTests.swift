// FineTuneTests/TapClockTests.swift
//
// A tap runs on the clock of the device the app really plays on. The aggregate takes that
// device as its clock when it is one of its outputs, and resamples the tap only when the two
// clocks differ.

import Testing
@testable import FineTune

private func source(_ uid: String, domain: UInt32? = nil, virtual: Bool = false) -> TapClock.Source {
    TapClock.Source(uid: uid, clockDomain: domain, isVirtual: virtual)
}

@Suite("TapClock — the aggregate's clock")
struct TapClockDeviceTests {

    @Test("The device the app plays on is the clock when it is one of the outputs")
    func sourceIsClock() {
        let clock = TapClock.clockDevice(
            subDeviceUIDs: ["airpods", "speakers"], sourceUID: "speakers",
            preferredUIDs: [], isBluetooth: { $0 == "airpods" })
        #expect(clock == "speakers")
    }

    @Test("Otherwise a user aggregate's main device")
    func userAggregateMain() {
        let clock = TapClock.clockDevice(
            subDeviceUIDs: ["dac", "speakers"], sourceUID: "hdmi",
            preferredUIDs: ["speakers"], isBluetooth: { _ in false })
        #expect(clock == "speakers")
    }

    @Test("Otherwise the first device that isn't Bluetooth")
    func avoidsBluetooth() {
        let clock = TapClock.clockDevice(
            subDeviceUIDs: ["airpods", "dac"], sourceUID: nil,
            preferredUIDs: [], isBluetooth: { $0 == "airpods" })
        #expect(clock == "dac")
    }

    @Test("Only Bluetooth devices: the first")
    func allBluetooth() {
        let clock = TapClock.clockDevice(
            subDeviceUIDs: ["airpods", "speaker-bt"], sourceUID: "hdmi",
            preferredUIDs: [], isBluetooth: { _ in true })
        #expect(clock == "airpods")
    }
}

@Suite("TapClock — resampling the tap")
struct TapClockDriftTests {

    @Test("App on the Mac speakers, sent to Bluetooth headphones: resampled")
    func otherClockIsCompensated() {
        #expect(TapClock.needsDriftCompensation(
            source: source("speakers", domain: 1), clockUID: "airpods",
            clockDomain: 7, clockIsBluetooth: true))
    }

    @Test("App playing on the clock device itself, Bluetooth or not: not resampled")
    func sameDeviceIsNotCompensated() {
        #expect(!TapClock.needsDriftCompensation(
            source: source("airpods"), clockUID: "airpods", clockDomain: nil, clockIsBluetooth: true))
        #expect(!TapClock.needsDriftCompensation(
            source: source("dac", domain: 3), clockUID: "dac", clockDomain: 3, clockIsBluetooth: false))
    }

    @Test("Two devices on one clock domain: not resampled")
    func sharedDomain() {
        #expect(!TapClock.needsDriftCompensation(
            source: source("speakers", domain: 1), clockUID: "headphone-jack",
            clockDomain: 1, clockIsBluetooth: false))
    }

    @Test("Domains unknown on different devices: resampled")
    func unknownDomains() {
        #expect(TapClock.needsDriftCompensation(
            source: source("speakers"), clockUID: "dac", clockDomain: nil, clockIsBluetooth: false))
    }

    @Test("AirPods Max on a cable: the hidden USB device behind the Bluetooth one is not resampled")
    func hiddenSource() {
        let usb = TapClock.Source(uid: "airpods-usb", clockDomain: nil, isVirtual: false, isHidden: true)
        #expect(!TapClock.needsDriftCompensation(
            source: usb, clockUID: "airpods-bt", clockDomain: nil, clockIsBluetooth: true))
    }

    @Test("A device of the same hardware as the clock is not resampled")
    func relatedSource() {
        let jack = TapClock.Source(uid: "headphones", clockDomain: nil, isVirtual: false, relatedUIDs: ["speakers"])
        #expect(!TapClock.needsDriftCompensation(
            source: jack, clockUID: "speakers", clockDomain: nil, clockIsBluetooth: false))
    }

    @Test("A virtual source is never resampled")
    func virtualSource() {
        #expect(!TapClock.needsDriftCompensation(
            source: source("blackhole", virtual: true), clockUID: "dac",
            clockDomain: 2, clockIsBluetooth: false))
    }

    @Test("Source unknown: the former rule, resampled unless the clock is Bluetooth")
    func unknownSource() {
        #expect(TapClock.needsDriftCompensation(source: nil, clockUID: "dac", clockDomain: 2, clockIsBluetooth: false))
        #expect(!TapClock.needsDriftCompensation(source: nil, clockUID: "airpods", clockDomain: nil, clockIsBluetooth: true))
    }
}
