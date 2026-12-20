import Foundation
import Testing
@testable import Sundae

/// Your birthday is a month and a day, kept on this phone, and can be changed or taken away.
struct BirthdayTests {
    @Test func aBirthdayIsAMonthAndADayThatCanBe() {
        #expect(MomentMemory.monthAndDay("03-14")?.month == 3)
        #expect(MomentMemory.monthAndDay("03-14")?.day == 14)
        #expect(MomentMemory.monthAndDay("02-29")?.day == 29, "a leap-day birthday is a birthday")
        #expect(MomentMemory.monthAndDay("02-30") == nil)
        #expect(MomentMemory.monthAndDay("13-01") == nil)
        #expect(MomentMemory.monthAndDay("") == nil)
        #expect(MomentMemory.monthAndDay(nil) == nil)
    }

    @Test func aDayPastTheEndOfItsMonthComesBackToTheLastOne() {
        #expect(MomentMemory.monthDay(month: 4, day: 31) == "04-30")
        #expect(MomentMemory.monthDay(month: 2, day: 31) == "02-29")
        #expect(MomentMemory.monthDay(month: 12, day: 25) == "12-25")
    }

    @Test func aBirthdayReadsAsAMonthAndDay() {
        #expect(MomentMemory.spoken("03-14") == "March 14")
        #expect(MomentMemory.spoken("12-01") == "December 1")
        #expect(MomentMemory.spoken(nil) == nil)
    }
}
