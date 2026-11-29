import UIKit

@MainActor
func nativeNavigationPage(containing view: UIView) -> (navigation: UINavigationController, owner: UIViewController)? {
    var responder: UIResponder? = view
    while let candidate = responder {
        if let controller = candidate as? UIViewController, let navigation = controller.navigationController {
            var owner = controller
            while let parent = owner.parent, parent !== navigation { owner = parent }
            guard owner.parent === navigation else { return nil }
            return (navigation, owner)
        }
        responder = candidate.next
    }
    return nil
}
