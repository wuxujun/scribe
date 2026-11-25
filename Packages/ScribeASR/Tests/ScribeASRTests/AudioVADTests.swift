import XCTest
@testable import ScribeASR

final class AudioVADTests: XCTestCase {
    private func makeSineWave(samples: Int, sampleRate: Double = 16000, frequency: Float = 440, amplitude: Float = 0.2) -> [Float] {
        (0..<samples).map { i in
            amplitude * sin(2.0 * .pi * frequency * Float(i) / Float(sampleRate))
        }
    }

    private func makeSilence(samples: Int) -> [Float] {
        Array(repeating: 0.0, count: samples)
    }

    func testRMSCalculation() {
        let silence = makeSilence(samples: 1600)
        let silenceRMS = AudioVAD.calculateRMS(silence)
        XCTAssertEqual(silenceRMS, 0.0, accuracy: 1e-6)

        let sineWave = makeSineWave(samples: 1600, amplitude: 0.2)
        let sineRMS = AudioVAD.calculateRMS(sineWave)
        // 峰值 0.2 的正弦波 RMS 约为 0.2 / sqrt(2) ≈ 0.1414
        XCTAssertEqual(sineRMS, 0.1414, accuracy: 0.02)
    }

    func testIsEntirelySilent() {
        let frameSamples = 480 // 30ms @ 16kHz
        let silence = makeSilence(samples: 48000)
        XCTAssertTrue(AudioVAD.isEntirelySilent(samples: silence, frameSamples: frameSamples, silenceThreshold: 0.02))

        let withSpeech = makeSineWave(samples: 4800) + makeSilence(samples: 43200)
        XCTAssertFalse(AudioVAD.isEntirelySilent(samples: withSpeech, frameSamples: frameSamples, silenceThreshold: 0.02))
    }

    func testEarlyCutOnSilenceStreak() {
        let frameSamples = 480 // 30ms
        let speechSamples = makeSineWave(samples: 480 * 10, amplitude: 0.2) // 300ms 语音
        let silenceSamples = makeSilence(samples: 480 * 25) // 750ms 静音 (超过 20 帧 / 0.6s 阈值)

        let input = speechSamples + silenceSamples

        let result = AudioVAD.analyze(
            samples: input,
            frameSamples: frameSamples,
            silenceThreshold: 0.02,
            silenceFramesThreshold: 20
        )

        XCTAssertTrue(result.hasSpeech)
        XCTAssertNotNil(result.earlyCutSampleIndex)
        // 预期切点在语音 10 帧 + 20 帧静音 = 30 帧处
        XCTAssertEqual(result.earlyCutSampleIndex, 480 * 30)
    }

    func testNoEarlyCutWhenSpeechContinues() {
        let frameSamples = 480
        // 连续 40 帧语音（1.2 秒），中途无静音
        let speechSamples = makeSineWave(samples: 480 * 40, amplitude: 0.2)

        let result = AudioVAD.analyze(
            samples: speechSamples,
            frameSamples: frameSamples,
            silenceThreshold: 0.02,
            silenceFramesThreshold: 20
        )

        XCTAssertTrue(result.hasSpeech)
        XCTAssertNil(result.earlyCutSampleIndex)
    }
}
