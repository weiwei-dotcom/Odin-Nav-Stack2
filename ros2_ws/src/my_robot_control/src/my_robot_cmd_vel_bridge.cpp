#include <algorithm>
#include <chrono>
#include <cmath>
#include <memory>
#include <string>

#include <geometry_msgs/msg/twist.hpp>
#include <rclcpp/rclcpp.hpp>

namespace my_robot_control
{

class CmdBridgeNode : public rclcpp::Node
{
public:
  CmdBridgeNode()
  : Node("my_robot_cmd_vel_bridge")
  {
    cmd_vel_topic_ = declare_parameter<std::string>("cmd_vel_topic", "/cmd_vel");
    target_topic_ = declare_parameter<std::string>(
      "target_topic", "/motion_ctrl/qr/set_velocity");
    max_linear_vel_ = declare_parameter<double>("max_linear_vel", 0.5);
    max_angular_vel_ = declare_parameter<double>("max_angular_vel", 0.8);
    cmd_vel_timeout_ = declare_parameter<double>("cmd_vel_timeout", 0.4);
    publish_rate_ = declare_parameter<double>("publish_rate", 50.0);

    if (max_linear_vel_ < 0.0) {
      RCLCPP_WARN(get_logger(), "max_linear_vel < 0, using 0.0");
      max_linear_vel_ = 0.0;
    }
    if (max_angular_vel_ < 0.0) {
      RCLCPP_WARN(get_logger(), "max_angular_vel < 0, using 0.0");
      max_angular_vel_ = 0.0;
    }
    if (cmd_vel_timeout_ <= 0.0) {
      RCLCPP_WARN(get_logger(), "cmd_vel_timeout=%.3f invalid, using 0.4s", cmd_vel_timeout_);
      cmd_vel_timeout_ = 0.4;
    }
    if (publish_rate_ <= 0.0) {
      RCLCPP_WARN(get_logger(), "publish_rate=%.1f invalid, using 50 Hz", publish_rate_);
      publish_rate_ = 50.0;
    }

    publisher_ = create_publisher<geometry_msgs::msg::Twist>(target_topic_, 10);

    subscription_ = create_subscription<geometry_msgs::msg::Twist>(
      cmd_vel_topic_, 10,
      [this](geometry_msgs::msg::Twist::ConstSharedPtr msg) {
        cmd_ = *msg;
        last_rx_ = now();
        has_cmd_ = true;
      });

    const auto period = std::chrono::duration<double>(1.0 / publish_rate_);
    timer_ = create_wall_timer(
      std::chrono::duration_cast<std::chrono::nanoseconds>(period),
      [this]() {tick();});

    RCLCPP_INFO(
      get_logger(),
      "my_robot_cmd_vel_bridge bridging %s -> %s (max_linear_vel=%.2f m/s, "
      "max_angular_vel=%.2f rad/s, cmd_vel_timeout=%.2f s, rate=%.0f Hz)",
      cmd_vel_topic_.c_str(), target_topic_.c_str(),
      max_linear_vel_, max_angular_vel_, cmd_vel_timeout_, publish_rate_);
  }

  void publishZero() {publishVelocity(0.0, 0.0);}

private:
  static double clampValue(double value, double limit)
  {
    return std::max(-limit, std::min(limit, value));
  }

  void publishVelocity(double vx, double wz)
  {
    geometry_msgs::msg::Twist out;
    out.linear.x = vx;
    out.angular.z = wz;
    publisher_->publish(out);
  }

  void tick()
  {
    double vx = 0.0;
    double wz = 0.0;
    const bool stale = !has_cmd_ ||
      (now() - last_rx_).seconds() > cmd_vel_timeout_;

    if (stale) {
      if (!was_stale_) {
        RCLCPP_WARN(
          get_logger(),
          "No %s command within %.2f s, publishing zero velocity",
          cmd_vel_topic_.c_str(), cmd_vel_timeout_);
        was_stale_ = true;
      }
    } else {
      was_stale_ = false;
      vx = clampValue(cmd_.linear.x, max_linear_vel_);
      wz = clampValue(cmd_.angular.z, max_angular_vel_);
    }

    publishVelocity(vx, wz);
  }

  std::string cmd_vel_topic_;
  std::string target_topic_;
  double max_linear_vel_;
  double max_angular_vel_;
  double cmd_vel_timeout_;
  double publish_rate_;

  geometry_msgs::msg::Twist cmd_;
  rclcpp::Time last_rx_{0, 0, RCL_ROS_TIME};
  bool has_cmd_{false};
  bool was_stale_{true};

  rclcpp::Publisher<geometry_msgs::msg::Twist>::SharedPtr publisher_;
  rclcpp::Subscription<geometry_msgs::msg::Twist>::SharedPtr subscription_;
  rclcpp::TimerBase::SharedPtr timer_;
};

}  // namespace my_robot_control

int main(int argc, char ** argv)
{
  rclcpp::init(argc, argv);
  auto node = std::make_shared<my_robot_control::CmdBridgeNode>();
  rclcpp::spin(node);
  node->publishZero();
  rclcpp::shutdown();
  return 0;
}
