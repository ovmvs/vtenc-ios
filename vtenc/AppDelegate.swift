//  AppDelegate.swift — the iOS 13 floor: scene lifecycle instead of the SwiftUI `@main App`.
//
//  `@main struct X: App` needs iOS 14, and the point of this file is to run on older test phones.
//  The scene lifecycle below is iOS 13 and still the modern path (it is what the system expects on
//  current iOS too, unlike the pre-scene app delegate).  No storyboard for the UI: the window hosts
//  ContentView directly.

import UIKit
import SwiftUI

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        true
    }

    // The scene manifest in Info.plist names this class, so the system creates the window scene.
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = UIHostingController(rootView: ContentView())
        window.makeKeyAndVisible()
        self.window = window
    }
}
