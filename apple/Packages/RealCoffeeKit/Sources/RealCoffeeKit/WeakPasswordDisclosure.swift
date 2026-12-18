public enum WeakPasswordDisclosure {
    public static func strength(for password: String) -> FfiPasswordStrength? {
        let assessment = RealCoffeeCore.assessPassword(password)
        return assessment.isWeak ? assessment.strength : nil
    }
}
