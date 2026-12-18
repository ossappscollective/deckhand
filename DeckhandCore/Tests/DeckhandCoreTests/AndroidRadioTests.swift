import Testing
@testable import DeckhandCore

@Test func aRadioIsSwitchedWithSvcAndAirplaneModeWithTheConnectivityService() {
    #expect(AndroidRadio.wifi.command(enabled: true) == "svc wifi enable")
    #expect(AndroidRadio.data.command(enabled: false) == "svc data disable")
    #expect(AndroidRadio.bluetooth.command(enabled: false) == "svc bluetooth disable")
    #expect(AndroidRadio.nfc.command(enabled: true) == "svc nfc enable")
    #expect(AndroidRadio.airplane.command(enabled: true) == "cmd connectivity airplane-mode enable")
}

@Test func theStatesAreWhatTheSettingsSayAndARadioWithoutASettingIsLeftOut() {
    let states = AndroidRadio.states(fromScript: "wifi=1\ndata=0\nbluetooth=2\nnfc=null\nairplane=0\n")
    #expect(states == [.wifi: true, .data: false, .bluetooth: true, .airplane: false])
}

@Test func theScriptAsksForEachRadiosSetting() {
    let script = AndroidRadio.stateScript
    #expect(script.contains("echo wifi=$(settings get global wifi_on)"))
    #expect(script.contains("echo nfc=$(settings get secure nfc_on)"))
    #expect(script.contains("echo airplane=$(settings get global airplane_mode_on)"))
}
