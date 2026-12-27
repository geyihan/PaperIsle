import Foundation
import Testing
@testable import PaperIsle

@Suite("OmniCapabilities")
struct OmniCapabilitiesTests {
    @Test("Default initialization leaves all capabilities unknown")
    func defaultInitialization() {
        let capabilities = OmniCapabilities()

        #expect(capabilities.planned == nil)
        #expect(capabilities.deferred == nil)
        #expect(capabilities.sequential == nil)
        #expect(capabilities.autoComplete == nil)
        #expect(capabilities.drop == nil)
        #expect(capabilities.notes == nil)
        #expect(capabilities.append == nil)
        #expect(capabilities.perspectives == nil)
        #expect(capabilities.declarations == nil)
        #expect(capabilities.exclusive == nil)

        for feature in OmniCapabilities.Feature.allCases {
            #expect(!capabilities.supports(feature))
        }
        #expect(!capabilities.canAppend)
    }

    @Test("Decodes sparse legacy JSON with missing, null, and extra keys")
    func sparseLegacyJSON() throws {
        let empty = try JSONDecoder().decode(OmniCapabilities.self, from: Data("{}".utf8))
        #expect(empty == OmniCapabilities())

        let sparseJSON = """
        {
            "planned": true,
            "notes": null,
            "legacyUnknownField": "ignored"
        }
        """
        let decoded = try JSONDecoder().decode(OmniCapabilities.self, from: Data(sparseJSON.utf8))

        #expect(decoded.planned == true)
        #expect(decoded.deferred == nil)
        #expect(decoded.sequential == nil)
        #expect(decoded.autoComplete == nil)
        #expect(decoded.drop == nil)
        #expect(decoded.notes == nil)
        #expect(decoded.append == nil)
        #expect(decoded.perspectives == nil)
        #expect(decoded.declarations == nil)
        #expect(decoded.exclusive == nil)
        #expect(decoded.supports(.planned))
        #expect(!decoded.supports(.notes))
    }

    @Test("Preserves explicit false values separately from nil")
    func explicitFalseValues() throws {
        let json = """
        {
            "planned": false,
            "deferred": false,
            "sequential": false,
            "autoComplete": false,
            "drop": false,
            "notes": false,
            "append": false,
            "perspectives": false,
            "declarations": false,
            "exclusive": false
        }
        """
        let decoded = try JSONDecoder().decode(OmniCapabilities.self, from: Data(json.utf8))

        #expect(decoded.planned == false)
        #expect(decoded.deferred == false)
        #expect(decoded.sequential == false)
        #expect(decoded.autoComplete == false)
        #expect(decoded.drop == false)
        #expect(decoded.notes == false)
        #expect(decoded.append == false)
        #expect(decoded.perspectives == false)
        #expect(decoded.declarations == false)
        #expect(decoded.exclusive == false)
        #expect(decoded != OmniCapabilities())

        for feature in OmniCapabilities.Feature.allCases {
            #expect(!decoded.supports(feature))
        }
        #expect(!decoded.canAppend)
    }

    @Test("Rejects wrong JSON value types")
    func wrongJSONTypes() {
        let invalidPayloads = [
            #"{"planned": "true"}"#,
            #"{"deferred": 1}"#,
            #"{"notes": []}"#,
            #"{"append": {}}"#
        ]

        let decoder = JSONDecoder()
        for payload in invalidPayloads {
            #expect(throws: DecodingError.self) {
                _ = try decoder.decode(OmniCapabilities.self, from: Data(payload.utf8))
            }
        }
    }

    @Test("Round-trips tri-state values through JSON encoding and decoding")
    func roundTrip() throws {
        let original = OmniCapabilities(
            planned: true,
            deferred: false,
            sequential: nil,
            autoComplete: true,
            drop: false,
            notes: true,
            append: nil,
            perspectives: false,
            declarations: true,
            exclusive: nil
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(OmniCapabilities.self, from: data)

        #expect(decoded == original)
        #expect(decoded.planned == true)
        #expect(decoded.deferred == false)
        #expect(decoded.sequential == nil)
        #expect(decoded.autoComplete == true)
        #expect(decoded.drop == false)
        #expect(decoded.notes == true)
        #expect(decoded.append == nil)
        #expect(decoded.perspectives == false)
        #expect(decoded.declarations == true)
        #expect(decoded.exclusive == nil)
    }

    @Test("supports(_:) returns true only for the matching observed feature")
    func everyFeatureSupport() {
        let cases: [(OmniCapabilities.Feature, OmniCapabilities, OmniCapabilities)] = [
            (.planned, OmniCapabilities(planned: true), OmniCapabilities(planned: false)),
            (.deferred, OmniCapabilities(deferred: true), OmniCapabilities(deferred: false)),
            (.sequential, OmniCapabilities(sequential: true), OmniCapabilities(sequential: false)),
            (.autoComplete, OmniCapabilities(autoComplete: true), OmniCapabilities(autoComplete: false)),
            (.drop, OmniCapabilities(drop: true), OmniCapabilities(drop: false)),
            (.notes, OmniCapabilities(notes: true), OmniCapabilities(notes: false)),
            (.append, OmniCapabilities(append: true), OmniCapabilities(append: false)),
            (.perspectives, OmniCapabilities(perspectives: true), OmniCapabilities(perspectives: false)),
            (.declarations, OmniCapabilities(declarations: true), OmniCapabilities(declarations: false)),
            (.window, OmniCapabilities(window: true), OmniCapabilities(window: false)),
            (.windowFocus, OmniCapabilities(windowFocus: true), OmniCapabilities(windowFocus: false)),
            (.contentTree, OmniCapabilities(contentTree: true), OmniCapabilities(contentTree: false)),
            (.folderSelection, OmniCapabilities(folderSelection: true), OmniCapabilities(folderSelection: false)),
            (.exclusive, OmniCapabilities(exclusive: true), OmniCapabilities(exclusive: false))
        ]

        #expect(OmniCapabilities.Feature.allCases.count == cases.count)

        for (targetFeature, observed, unavailable) in cases {
            for feature in OmniCapabilities.Feature.allCases {
                #expect(observed.supports(feature) == (feature == targetFeature))
                #expect(!unavailable.supports(feature))
            }
        }
    }

    @Test("canAppend requires both notes and append to be true")
    func canAppendPrerequisites() {
        let states: [Bool?] = [nil, false, true]

        for notes in states {
            for append in states {
                let capabilities = OmniCapabilities(notes: notes, append: append)
                let expected = (notes == true && append == true)
                #expect(capabilities.canAppend == expected)
            }
        }

        let appendOnly = OmniCapabilities(notes: nil, append: true)
        #expect(appendOnly.supports(.append))
        #expect(!appendOnly.supports(.notes))
        #expect(!appendOnly.canAppend)
    }
}
